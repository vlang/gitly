#!/usr/bin/env python3
"""Exercise a running Gitly build with real, daemonless registry clients.

Build Gitly with SQLite and OpenSSL, then run:

    python3 tests/registry_client.py --binary /path/to/gitly --crane /path/to/crane

The crane executable may also be available on PATH. Add --docker /path/to/docker
to check Docker CLI login and manifest inspection without starting a daemon.
The test downloads nothing. It creates an isolated configuration, database,
storage, users, tokens and client credentials in a temporary directory, and
removes them on exit. Pass --keep to retain those files when investigating a
failure. No existing Gitly instance or Docker configuration is used.
"""

import argparse
import base64
import hashlib
import http.cookies
import io
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def expect(actual, expected, context):
    if actual != expected:
        raise AssertionError(f"{context}: expected {expected!r}, got {actual!r}")


def passed(name):
    print(f"PASS: {name}", flush=True)


def executable(value):
    resolved = shutil.which(value)
    if resolved is None:
        raise argparse.ArgumentTypeError(f"Executable not found: {value}")
    return Path(resolved).resolve()


class RegistryCheck:
    def __init__(self, args):
        self.args = args
        self.root = Path(tempfile.mkdtemp(prefix="gitly-registry-client-"))
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.port = sock.getsockname()[1]
        self.host = f"127.0.0.1:{self.port}"
        self.base = f"http://{self.host}"
        self.opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({}), NoRedirect()
        )
        self.process = None
        self.log = (self.root / "server.log").open("w")
        # A separate working directory prevents log or configuration writes to
        # the checkout and avoids accidentally using its deployment settings.
        shutil.copytree(args.repo / "static", self.root / "static")
        config = {
            "hostname": self.host,
            "repo_storage_path": str(self.root / "repos"),
            "archive_path": str(self.root / "archives"),
            "avatars_path": str(self.root / "avatars"),
            "object_storage_path": str(self.root / "objects"),
            "sqlite": {"path": str(self.root / "gitly.sqlite")},
            "cookie_secure": False,
            "ssh_enabled": False,
        }
        (self.root / "config.json").write_text(json.dumps(config))
        self.server_env = {
            key: value
            for key, value in os.environ.items()
            if not key.startswith(("GITLY_", "PG")) and key != "DATABASE_URL"
        }
        self.server_env.update({
            "GITLY_PORT": str(self.port),
            "GITLY_SQLITE_PATH": str(self.root / "gitly.sqlite"),
            "TMPDIR": str(self.root),
        })

    def request(self, method, path, data=None, headers=None):
        if isinstance(data, dict):
            data = urllib.parse.urlencode(data).encode()
            headers = {
                "Content-Type": "application/x-www-form-urlencoded",
                **(headers or {}),
            }
        req = urllib.request.Request(
            self.base + path, data=data, headers=headers or {}, method=method
        )
        try:
            response = self.opener.open(req, timeout=20)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            return response.status, response.headers, response.read()

    def start(self):
        self.process = subprocess.Popen(
            [str(self.args.binary)], cwd=self.root, env=self.server_env,
            stdout=self.log, stderr=subprocess.STDOUT,
        )
        for _ in range(100):
            if self.process.poll() is not None:
                raise AssertionError("Gitly exited before it became ready")
            try:
                self.request("GET", "/")
                return
            except (OSError, urllib.error.URLError):
                time.sleep(0.1)
        raise AssertionError("Timed out waiting for Gitly")

    def stop(self):
        if self.process is not None and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()

    def close(self):
        self.stop()
        self.log.close()
        if self.args.keep:
            print(f"Test data: {self.root}", flush=True)
        else:
            shutil.rmtree(self.root)

    @staticmethod
    def cookie(headers, name):
        for value in headers.get_all("Set-Cookie", []):
            cookies = http.cookies.SimpleCookie(value)
            if name in cookies:
                return cookies[name].value
        raise AssertionError(f"Missing cookie: {name}")

    @staticmethod
    def basic(username, password):
        value = base64.b64encode(f"{username}:{password}".encode()).decode()
        return {"Authorization": f"Basic {value}"}

    def register(self, username):
        status, headers, _ = self.request("POST", "/register", {
            "username": username,
            "password": "testpass123",
            "email": f"{username}@example.com",
            "no_redirect": "1",
        })
        expect(status, 200, f"Register {username}")
        return self.cookie(headers, "token")

    def token(self, username, session, write=True):
        form = {
            "name": "integration-write" if write else "integration-read",
            "scope_read_repository": "on",
            "expires_in_days": "7",
        }
        if write:
            form["scope_write_repository"] = "on"
        status, headers, _ = self.request(
            "POST", f"/{username}/settings/api-tokens", form,
            {"Cookie": f"token={session}"},
        )
        if status not in (302, 303):
            raise AssertionError(f"Token creation returned {status}")
        return self.cookie(headers, "new_api_token")

    def repository(self, name, session, private=False):
        status, _, body = self.request("POST", "/new", {
            "name": name,
            "description": "Local registry integration test",
            "clone_url": "",
            "repo_visibility": "private" if private else "public",
            "no_redirect": "1",
        }, {"Cookie": f"token={session}"})
        expect((status, body), (200, b"ok"), f"Create repository {name}")

    def credentials(self, name, username=None, password=None):
        path = self.root / name
        path.mkdir(exist_ok=True)
        config = {"auths": {}}
        if username:
            auth = base64.b64encode(f"{username}:{password}".encode()).decode()
            config["auths"][self.host] = {"auth": auth}
        (path / "config.json").write_text(json.dumps(config))
        return path

    def client(self, tool, config, argv, fail=False, stdin=None):
        env = {
            key: value for key, value in os.environ.items()
            if not key.startswith("DOCKER_")
        }
        env.update({
            "DOCKER_CONFIG": str(config),
            "DOCKER_HOST": f"unix://{self.root}/no-docker-daemon.sock",
            "NO_PROXY": "127.0.0.1,localhost",
            "no_proxy": "127.0.0.1,localhost",
        })
        proc = subprocess.run(
            [str(tool), *argv], env=env, input=stdin, capture_output=True, timeout=60
        )
        if fail:
            if proc.returncode == 0:
                raise AssertionError(f"Unexpected client success: {argv}")
        elif proc.returncode != 0:
            raise AssertionError(
                f"{tool.name} {argv} failed: {proc.stderr.decode(errors='replace')}"
            )
        return proc.stdout

    def crane(self, config, *argv, fail=False):
        return self.client(self.args.crane, config, ["--insecure", *argv], fail)

    def run(self):
        self.start()
        session = self.register("registryowner")
        self.repository("images", session)
        self.repository("private", session, private=True)
        self.repository("copy", session)
        owner_token = self.token("registryowner", session)
        read_token = self.token("registryowner", session, write=False)
        outsider = self.register("registryother")
        other_token = self.token("registryother", outsider)
        owner = self.credentials("owner", "registryowner", owner_token)
        reader = self.credentials("readonly", "registryowner", read_token)
        other = self.credentials("other", "registryother", other_token)
        anonymous = self.credentials("anonymous")
        passed("HTTP setup using users, repositories and scoped personal access tokens")

        payload = b"gitly registry round-trip\n\x00\xff"
        layer = self.root / "layer.tar"
        with tarfile.open(layer, "w") as archive:
            member = tarfile.TarInfo("hello.txt")
            member.size = len(payload)
            member.mode = 0o644
            archive.addfile(member, io.BytesIO(payload))
        image = f"{self.host}/registryowner/images"
        private = f"{self.host}/registryowner/private"
        self.crane(owner, "append", "--oci-empty-base", "-f", str(layer), "-t", image + ":oci")
        passed("crane OCI image push")
        self.crane(owner, "append", "-f", str(layer), "-t", image + ":docker")
        passed("crane Docker schema-2 image push")

        for tag, media in [
            ("oci", "application/vnd.oci.image.manifest.v1+json"),
            ("docker", "application/vnd.docker.distribution.manifest.v2+json"),
        ]:
            self.crane(anonymous, "manifest", f"{image}:{tag}")
            path = f"/v2/registryowner/images/manifests/{tag}"
            status, headers, body = self.request("GET", path)
            expect(status, 200, "Anonymous public manifest")
            digest = "sha256:" + hashlib.sha256(body).hexdigest()
            expect(headers["Docker-Content-Digest"], digest, "Manifest content digest")
            expect(headers["Content-Type"].split(";")[0], media, "Manifest media type")
            actual = self.crane(anonymous, "digest", f"{image}:{tag}").decode().strip()
            expect(actual, digest, "crane manifest digest")
            status, headers, head_body = self.request("HEAD", path)
            expect(status, 200, "Manifest HEAD")
            expect(int(headers["Content-Length"]), len(body), "HEAD manifest length")
            expect(head_body, b"", "HEAD response body")
            output = self.root / f"{tag}-export.tar"
            self.crane(anonymous, "export", f"{image}@{digest}", str(output))
            with tarfile.open(output) as archive:
                expect(archive.extractfile("hello.txt").read(), payload, "Layer bytes")
        passed("anonymous public OCI/Docker pulls, exact layer bytes, digests and HEAD lengths")

        self.crane(owner, "index", "append", "-m", image + ":oci", "-m", image + ":docker", "-t", image + ":multi")
        index = json.loads(self.crane(anonymous, "manifest", image + ":multi"))
        expect(index["mediaType"], "application/vnd.oci.image.index.v1+json", "OCI index type")
        expect(len(index["manifests"]), 2, "OCI index entries")
        self.crane(anonymous, "pull", image + ":multi", str(self.root / "multi-layout"), "--format=oci")
        self.crane(owner, "index", "append", "--docker-empty-base", "-m", image + ":docker", "-t", image + ":docker-list")
        index = json.loads(self.crane(anonymous, "manifest", image + ":docker-list"))
        expect(index["mediaType"], "application/vnd.docker.distribution.manifest.list.v2+json", "Docker list type")
        passed("crane OCI image index and Docker manifest-list push/pull")

        self.crane(owner, "copy", image + ":oci", private + ":private")
        self.crane(owner, "manifest", private + ":private")
        self.crane(reader, "manifest", private + ":private")
        self.crane(anonymous, "manifest", private + ":private", fail=True)
        self.crane(other, "manifest", private + ":private", fail=True)
        self.crane(reader, "tag", private + ":private", "denied", fail=True)
        self.crane(other, "tag", image + ":oci", "denied", fail=True)
        passed("private pull permissions and denied read-only/outsider writes")

        status, _, _ = self.request("GET", "/v2/", headers=self.basic("registryowner", "wrong-password"))
        expect(status, 401, "Invalid registry credentials")
        status, _, _ = self.request("GET", "/v2/", headers=self.basic("registryowner", owner_token))
        expect(status, 200, "Valid registry credentials")
        passed("registry login credential validation")

        if self.args.docker:
            docker_config = self.credentials("docker")
            self.client(self.args.docker, docker_config,
                        ["login", self.host, "--username", "registryowner", "--password-stdin"],
                        stdin=(owner_token + "\n").encode())
            self.client(self.args.docker, docker_config,
                        ["manifest", "inspect", "--insecure", private + ":private"])
            self.client(self.args.docker, anonymous,
                        ["manifest", "inspect", "--insecure", image + ":multi"])
            passed("Docker CLI login, private manifest inspection and anonymous public inspection")

        status, headers, body = self.request("GET", "/v2/registryowner/images/tags/list?n=1")
        expect(status, 200, "Tag listing")
        tags = json.loads(body)["tags"]
        expect(len(tags), 1, "Tag page size")
        if not headers.get("Link"):
            raise AssertionError("Tag list is missing its continuation Link")
        next_path = headers["Link"].split("<")[1].split(">")[0]
        status, _, body = self.request("GET", next_path)
        expect(status, 200, "Next tag page")
        if json.loads(body)["tags"][0] <= tags[0]:
            raise AssertionError("Tag pagination did not advance")
        passed("paginated tag discovery")

        auth = self.basic("registryowner", owner_token)
        status, headers, _ = self.request("POST", "/v2/registryowner/private/blobs/uploads/", b"", auth)
        expect(status, 202, "Start upload")
        location = headers["Location"]
        chunk = b"first chunk of a private blob"
        status, headers, _ = self.request("PATCH", location, chunk, {
            **auth, "Content-Type": "application/octet-stream",
            "Content-Range": f"0-{len(chunk) - 1}",
        })
        expect(status, 202, "First upload chunk")
        location = headers["Location"]
        status, headers, _ = self.request("GET", location, headers=auth)
        expect(status, 204, "Upload status")
        expect(headers["Range"], f"0-{len(chunk) - 1}", "Upload range")
        final = b" plus its final bytes"
        digest = "sha256:" + hashlib.sha256(chunk + final).hexdigest()
        status, _, _ = self.request("PUT", location + "?digest=" + digest, final, {
            **auth, "Content-Type": "application/octet-stream",
            "Content-Range": f"{len(chunk)}-{len(chunk + final) - 1}",
        })
        expect(status, 201, "Complete upload with final chunk")
        status, _, body = self.request("GET", "/v2/registryowner/private/blobs/" + digest, headers=auth)
        expect((status, body), (200, chunk + final), "Private blob round trip")
        status, _, _ = self.request("GET", "/v2/registryowner/images/blobs/" + digest)
        expect(status, 404, "Repository-scoped blob membership")
        status, headers, _ = self.request("POST", "/v2/registryowner/private/blobs/uploads/", b"", auth)
        expect(status, 202, "Start cancellable upload")
        cancel = headers["Location"]
        status, _, _ = self.request("DELETE", cancel, headers=auth)
        expect(status, 204, "Cancel upload")
        status, _, _ = self.request("GET", cancel, headers=auth)
        expect(status, 404, "Cancelled upload")
        passed("upload status, final-chunk completion, cancellation and blob isolation")

        copy = f"{self.host}/registryowner/copy:temporary"
        self.crane(owner, "copy", image + ":oci", copy)
        copy_digest = self.crane(owner, "digest", copy).decode().strip()
        self.crane(owner, "delete", f"{self.host}/registryowner/copy@{copy_digest}")
        self.crane(owner, "manifest", copy, fail=True)
        self.crane(anonymous, "manifest", image + ":oci")
        passed("manifest deletion preserves content in another repository")

        self.stop()
        self.start()
        self.crane(owner, "manifest", private + ":private")
        output = self.root / "restart-export.tar"
        self.crane(anonymous, "export", image + ":oci", str(output))
        with tarfile.open(output) as archive:
            expect(archive.extractfile("hello.txt").read(), payload, "Persisted layer bytes")
        passed("images and permissions persist across server restart")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--binary", type=executable, required=True, help="Gitly built with -d sqlite -d use_openssl")
    parser.add_argument("--crane", type=executable, default="crane", help="crane executable (default: PATH)")
    parser.add_argument("--docker", type=executable, help="optional Docker CLI executable; no daemon is needed")
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent, help="checkout containing static assets")
    parser.add_argument("--keep", action="store_true", help="retain isolated test files for diagnosis")
    args = parser.parse_args()
    args.repo = args.repo.resolve()
    check = RegistryCheck(args)
    try:
        check.run()
        print("ALL REGISTRY CLIENT CHECKS PASSED", flush=True)
    except Exception:
        check.log.flush()
        print((check.root / "server.log").read_text(errors="replace")[-8000:], flush=True)
        raise
    finally:
        check.close()


if __name__ == "__main__":
    main()
