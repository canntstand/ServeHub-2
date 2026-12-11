package main

import (
    "archive/zip"
    "bytes"
    "context"
    "encoding/json"
    "errors"
    "io"
    "net/http"
    "net/http/httptest"
    "os"
    "path/filepath"
    "strings"
    "testing"
    "time"
)

func setProjectTestAPI(t *testing.T, handler http.Handler) *httptest.Server {
    t.Helper()
    server := httptest.NewServer(handler)
    previous := projectRepositoryAPI
    projectRepositoryAPI = server.URL
    t.Cleanup(func() { projectRepositoryAPI = previous; server.Close() })
    return server
}

func setProjectTestArchiveURL(t *testing.T, server *httptest.Server) {
    t.Helper()
    previous := projectArchiveURL
    projectArchiveURL = func(sha string) string { return server.URL + "/archive/" + sha }
    t.Cleanup(func() { projectArchiveURL = previous })
}

func TestGetProjectVersionsAllowsMissingDevBranch(t *testing.T) {
    home := t.TempDir()
    t.Setenv("HOME", home)
    t.Setenv("XDG_CONFIG_HOME", filepath.Join(home, ".config"))
    sha := strings.Repeat("a", 40)
    server := setProjectTestAPI(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
        switch {
        case r.URL.Path == "/releases/latest":
            _ = json.NewEncoder(w).Encode(map[string]any{"tag_name":"v1.2.3","published_at":"2026-12-01T10:00:00Z"})
        case r.URL.Path == "/tags":
            _ = json.NewEncoder(w).Encode([]map[string]any{{"name":"v1.2.3","commit":map[string]string{"sha":sha}}})
        case r.URL.Path == "/branches/dev":
            http.NotFound(w, r)
        default:
            http.NotFound(w, r)
        }
    }))
    defer server.Close()
    result := (&App{}).GetProjectVersions()
    if !result.Success { t.Fatalf("expected versions without dev branch: %s", result.Message) }
    if result.LatestRelease.Ref != "v1.2.3" || result.LatestRelease.CommitSHA != sha { t.Fatalf("unexpected latest release: %#v", result.LatestRelease) }
    if len(result.Tags) != 1 || result.Tags[0].Ref != "v1.2.3" { t.Fatalf("unexpected tags: %#v", result.Tags) }
    if result.Dev.Ref != "" { t.Fatalf("missing dev branch should be optional: %#v", result.Dev) }
}

func TestResolveProjectVersionRejectsChangedTagSHA(t *testing.T) {
    sha := strings.Repeat("b", 40)
    setProjectTestAPI(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
        switch r.URL.Path {
        case "/tags":
            _ = json.NewEncoder(w).Encode([]map[string]any{{"name":"v2.0.0","commit":map[string]string{"sha":sha}}})
        case "/commits/v2.0.0":
            _ = json.NewEncoder(w).Encode(map[string]string{"sha":sha})
        default:
            http.NotFound(w, r)
        }
    }))
    _, err := resolveProjectVersion("tag", "v2.0.0", strings.Repeat("c", 40))
    if err == nil || !strings.Contains(err.Error(), "другой commit") { t.Fatalf("expected stale tag SHA rejection, got %v", err) }
}

func TestResolveProjectVersionPinsDevBranchSHA(t *testing.T) {
    sha := strings.Repeat("d", 40)
    setProjectTestAPI(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
        if r.URL.Path != "/branches/dev" { http.NotFound(w, r); return }
        _ = json.NewEncoder(w).Encode(map[string]any{"commit":map[string]string{"sha":sha}})
    }))
    result, err := resolveProjectVersion("dev", "dev", sha)
    if err != nil { t.Fatalf("resolveProjectVersion: %v", err) }
    if !result.Success || result.CommitSHA != sha || result.Ref != "dev" { t.Fatalf("unexpected resolution: %#v", result) }
}

func createProjectTestArchive(t *testing.T, sha string) []byte {
    t.Helper()
    files := map[string]string{
        "docker-compose.ansible.yaml":"services:\n  ansible:\n    image: test\n",
        "docker-compose.local.yaml":"new project version\n",
        "docker-compose.remote.yaml":"remote compose\n",
        "ansible/deploy.yml":"tasks:\n  - name: checkout\n    ansible.builtin.git:\n      repo: \"https://github.com/canntstand/ServeHub-2.git\"\n      dest: \"/home/{{ deploy_user }}/ServeHub-2\"\n      version: dev\n",
        "ansible/tasks/bootstrap_os.yml":"- name: bootstrap\n",
        "ansible/tasks/setup_local.yml":"- name: local\n",
        "ansible/tasks/setup_remote.yml":"- name: remote\n",
        "ansible/vars/secrets.yml.example":"server_name: example.test\n",
        "scripts/ansible-entrypoint.sh":"#!/bin/sh\nexit 0\n",
    }
    var buffer bytes.Buffer
    writer := zip.NewWriter(&buffer)
    root := "ServeHub-2-" + sha[:12]
    for path, value := range files {
        entry, err := writer.Create(root + "/" + path)
        if err != nil { t.Fatalf("create ZIP entry %s: %v", path, err) }
        if _, err := io.WriteString(entry, value); err != nil { t.Fatalf("write ZIP entry %s: %v", path, err) }
    }
    if err := writer.Close(); err != nil { t.Fatalf("close ZIP: %v", err) }
    return buffer.Bytes()
}

func setupVerifiedProjectForUpdate(t *testing.T, directory string) {
    t.Helper()
    if err := os.MkdirAll(directory, 0755); err != nil { t.Fatal(err) }
    writeMinimalProjectForIntegrityTest(t, directory)
    write := func(relative, value string, mode os.FileMode) {
        t.Helper()
        full := filepath.Join(directory, filepath.FromSlash(relative))
        if err := os.MkdirAll(filepath.Dir(full), 0755); err != nil { t.Fatal(err) }
        if err := os.WriteFile(full, []byte(value), mode); err != nil { t.Fatal(err) }
    }
    write("docker-compose.local.yaml", "old project version\n", 0644)
    write("ansible/vars/secrets.yml", "server_name: preserved.example.test\n", 0600)
    write(".env", "USER_SETTING=preserved\n", 0600)
    write("custom-data/notes.txt", "user data\n", 0600)
    fingerprint, err := projectIntegrityFingerprint(directory)
    if err != nil { t.Fatalf("projectIntegrityFingerprint: %v", err) }
    oldSHA := strings.Repeat("e", 40)
    metadata := ProjectVersionMetadata{
        SchemaVersion:1, SourceMode:"dev", SourceRef:"dev", ResolvedRef:"dev",
        CommitSHA:oldSHA, DisplayName:"Existing test version",
        InstalledAt:"2026-12-01T00:00:00Z", IntegritySHA256:fingerprint,
    }
    if err := writeProjectMetadata(directory, metadata); err != nil { t.Fatalf("writeProjectMetadata: %v", err) }
    state := getProjectInstallState(directory)
    if !state.Complete || !state.KnownVersion || !state.IntegrityVerified { t.Fatalf("fixture is not verified: %#v", state) }
}

func setupProjectUpdateServer(t *testing.T, sha string) *httptest.Server {
    t.Helper()
    archive := createProjectTestArchive(t, sha)
    server := setProjectTestAPI(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
        switch {
        case r.URL.Path == "/branches/dev":
            _ = json.NewEncoder(w).Encode(map[string]any{"commit":map[string]string{"sha":sha}})
        case r.URL.Path == "/archive/" + sha:
            w.Header().Set("Content-Type", "application/zip")
            _, _ = w.Write(archive)
        default:
            http.NotFound(w, r)
        }
    }))
    setProjectTestArchiveURL(t, server)
    return server
}

func TestInstallProjectVersionUpdatesVerifiedProjectAndKeepsBackup(t *testing.T) {
    newSHA := strings.Repeat("f", 40)
    server := setupProjectUpdateServer(t, newSHA)
    defer server.Close()
    parent := t.TempDir()
    target := filepath.Join(parent, "ServeHub-2")
    setupVerifiedProjectForUpdate(t, target)
    result := installProjectVersion(context.Background(), target, "update", "dev", "dev", newSHA, true, false)
    if !result.Success { t.Fatalf("expected update success: %s", result.Message) }
    state := getProjectInstallState(target)
    if !state.Complete || !state.KnownVersion || !state.IntegrityVerified || state.Metadata.CommitSHA != newSHA {
        t.Fatalf("new version is not verified: %#v", state)
    }
    code, err := os.ReadFile(filepath.Join(target, "docker-compose.local.yaml"))
    if err != nil || string(code) != "new project version\n" { t.Fatalf("new code missing: content=%q err=%v", code, err) }
    for relative, want := range map[string]string{
        "ansible/vars/secrets.yml":"server_name: preserved.example.test\n",
        ".env":"USER_SETTING=preserved\n",
        "custom-data/notes.txt":"user data\n",
    } {
        got, readErr := os.ReadFile(filepath.Join(target, filepath.FromSlash(relative)))
        if readErr != nil || string(got) != want { t.Fatalf("user file %s not preserved: content=%q err=%v", relative, got, readErr) }
    }
    entries, err := os.ReadDir(parent)
    if err != nil { t.Fatal(err) }
    backupFound := false
    for _, entry := range entries {
        if !strings.HasPrefix(entry.Name(), ".servehub-backup-") { continue }
        backupFound = true
        oldCode, readErr := os.ReadFile(filepath.Join(parent, entry.Name(), "docker-compose.local.yaml"))
        if readErr != nil || string(oldCode) != "old project version\n" { t.Fatalf("backup missing old code: content=%q err=%v", oldCode, readErr) }
    }
    if !backupFound { t.Fatal("update did not retain backup of previous installation") }
}

func TestInstallProjectVersionRestoresBackupWhenActivationFails(t *testing.T) {
    newSHA := strings.Repeat("f", 40)
    server := setupProjectUpdateServer(t, newSHA)
    defer server.Close()
    parent := t.TempDir()
    target := filepath.Join(parent, "ServeHub-2")
    setupVerifiedProjectForUpdate(t, target)
    previousRename := projectDirectoryRename
    projectDirectoryRename = func(oldPath, newPath string) error {
        if filepath.Base(oldPath) == "project" && newPath == target { return errors.New("simulated activation failure") }
        return os.Rename(oldPath, newPath)
    }
    t.Cleanup(func() { projectDirectoryRename = previousRename })
    result := installProjectVersion(context.Background(), target, "update", "dev", "dev", newSHA, true, false)
    if result.Success { t.Fatal("expected activation failure") }
    oldCode, err := os.ReadFile(filepath.Join(target, "docker-compose.local.yaml"))
    if err != nil || string(oldCode) != "old project version\n" { t.Fatalf("old project not restored: content=%q err=%v", oldCode, err) }
    oldSecrets, err := os.ReadFile(filepath.Join(target, "ansible", "vars", "secrets.yml"))
    if err != nil || string(oldSecrets) != "server_name: preserved.example.test\n" { t.Fatalf("old secrets not restored: content=%q err=%v", oldSecrets, err) }
    entries, err := os.ReadDir(parent)
    if err != nil { t.Fatal(err) }
    for _, entry := range entries {
        if strings.HasPrefix(entry.Name(), ".servehub-backup-") { t.Fatalf("rollback left detached backup: %s", entry.Name()) }
    }
}

func TestInstallProjectVersionRejectsUpdateWithoutExistingDirectory(t *testing.T) {
    target := filepath.Join(t.TempDir(), "ServeHub-2")
    result := installProjectVersion(context.Background(), target, "update", "dev", "dev", strings.Repeat("a", 40), true, false)
    if result.Success || !strings.Contains(result.Message, "нет установки для обновления") { t.Fatalf("expected missing-install rejection, got %#v", result) }
}

func TestInstallProjectVersionRejectsPartialInstallWithoutChangingIt(t *testing.T) {
    target := filepath.Join(t.TempDir(), "ServeHub-2")
    if err := os.MkdirAll(target, 0755); err != nil { t.Fatal(err) }
    metadataPath := filepath.Join(target, ".servehub-version.json")
    original := []byte("{broken metadata")
    if err := os.WriteFile(metadataPath, original, 0600); err != nil { t.Fatal(err) }
    result := installProjectVersion(context.Background(), target, "update", "dev", "dev", strings.Repeat("a", 40), true, true)
    if result.Success || !strings.Contains(result.Message, "неполная установка") { t.Fatalf("expected partial install rejection, got %#v", result) }
    after, err := os.ReadFile(metadataPath)
    if err != nil || !bytes.Equal(after, original) { t.Fatalf("partial installation modified: content=%q err=%v", after, err) }
}


func TestInstallProjectVersionCancellationDuringDownloadKeepsExistingInstallation(t *testing.T) {
    newSHA := strings.Repeat("f", 40)
    archiveStarted := make(chan struct{})
    server := setProjectTestAPI(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
        switch r.URL.Path {
        case "/branches/dev":
            _ = json.NewEncoder(w).Encode(map[string]any{"commit": map[string]string{"sha": newSHA}})
        case "/archive/" + newSHA:
            close(archiveStarted)
            <-r.Context().Done()
        default:
            http.NotFound(w, r)
        }
    }))
    defer server.Close()
    setProjectTestArchiveURL(t, server)

    parent := t.TempDir()
    target := filepath.Join(parent, "ServeHub-2")
    setupVerifiedProjectForUpdate(t, target)

    ctx, cancel := context.WithCancel(context.Background())
    defer cancel()
    resultChannel := make(chan CheckResult, 1)
    go func() {
        resultChannel <- installProjectVersion(ctx, target, "update", "dev", "dev", newSHA, true, false)
    }()

    select {
    case <-archiveStarted:
    case <-time.After(5 * time.Second):
        cancel()
        t.Fatal("archive download did not start")
    }
    cancel()

    result := <-resultChannel
    if result.Success {
        t.Fatal("cancelled update unexpectedly succeeded")
    }
    oldCode, err := os.ReadFile(filepath.Join(target, "docker-compose.local.yaml"))
    if err != nil || string(oldCode) != "old project version\n" {
        t.Fatalf("cancellation changed the existing project: content=%q err=%v", oldCode, err)
    }
    oldSecrets, err := os.ReadFile(filepath.Join(target, "ansible", "vars", "secrets.yml"))
    if err != nil || string(oldSecrets) != "server_name: preserved.example.test\n" {
        t.Fatalf("cancellation changed existing secrets: content=%q err=%v", oldSecrets, err)
    }
    entries, err := os.ReadDir(parent)
    if err != nil {
        t.Fatal(err)
    }
    for _, entry := range entries {
        if strings.HasPrefix(entry.Name(), ".servehub-backup-") {
            t.Fatalf("cancelled update created a backup despite never switching versions: %s", entry.Name())
        }
    }
}
