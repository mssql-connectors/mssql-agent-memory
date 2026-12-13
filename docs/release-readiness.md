# Release readiness and workflow drafts

**Status: proposal, not an enabled release pipeline. Risk tier: YELLOW.**
No package, release or tag is created by this document. The YAML below is inert
Markdown, not a file in `.github/workflows/`. This session cannot modify executable
workflows; an authorized maintainer must review and activate them separately.
Merging this deliverable does not publish anything or enable CodeQL.

## Proposed version policy

Use one coordinated version for the two Python packages and two NuGet packages.
Keep SQL schema versioning separate from package versioning. The repository
currently declares Python `0.1.0a1`, .NET `0.1.0-alpha.1`, and schema version `2`.
No version is changed by this proposal, and publication/availability is unverified.

| Release | Git tag / NuGet version | Python PEP 440 version |
| --- | --- | --- |
| Current alpha candidate | `v0.1.0-alpha.1` / `0.1.0-alpha.1` | `0.1.0a1` |
| Beta example | `v0.1.0-beta.1` / `0.1.0-beta.1` | `0.1.0b1` |
| Release candidate example | `v0.1.0-rc.1` / `0.1.0-rc.1` | `0.1.0rc1` |
| Stable example (not a stability claim) | `v0.1.0` / `0.1.0` | `0.1.0` |

During 0.x, reserve minor increments for breaking API/storage changes and patch
increments for compatible fixes. After 1.0, follow SemVer: major for incompatible
public API changes. Every schema break needs explicit migration guidance and
Python/.NET compatibility evidence; never infer migration support from a version.
Keep both `pyproject.toml` versions, the Python adapter's exact core dependency,
and `dotnet/Directory.Build.props` synchronized. Preserve immutable release tags
and never overwrite a published version. Fix a bad release with a new version.

## Owner setup and release gates (required before activation)

1. Complete independent PilotSwarm review and explicit owner approval. Verify
   current schema-v2 .NET, Python/.NET interoperability, live SQL and sample/model
   evidence; historical v1 results are not substitutes. The isolated runner used
   for this deliverable rejected `python` and `dotnet` before process start.
2. Review package names/ownership and distribution metadata. The root LICENSE is
   the complete MIT text, copyright 2026 mssql-connectors; it is unchanged. Root
   license correctness is **not** proof that built distributions include it.
   Current Python manifests omit explicit readme/license metadata and .NET props
   omit PackageLicenseExpression. Add/review distribution metadata and inspect
   wheel, sdist and nupkg contents in a separate packaging change before release.
   Require strict metadata checks and confirm canonical SQL resources are present
   in both wheel-from-sdist and .NET packages. Do not weaken checks to publish.
3. Pin every action below to a reviewed full commit SHA before activation. Major
   tags are readable draft placeholders, not supply-chain verification. Confirm
   action/runner availability and .NET 10 support, then validate the workflows
   with GitHub Actions/CodeQL. There is no CodeQL or OIDC execution evidence yet.
4. In GitHub Settings -> Environments create **pypi** and **nuget** before copying
   the publishing workflow. Configure required human reviewers, prevent self-review,
   disable administrator bypass where supported, and restrict deployment refs to
   selected **tags** matching `v*` (do not allow branches). A reviewer other than
   the person triggering the run must approve. If your plan cannot enforce these
   protections, do not activate publishing. Protect release tags against deletion
   and movement using repository rules and limit who can create them. Reviewers
   must confirm the tag names an approved commit on main, not merely trust `v*`.
5. In PyPI, for **each** project `azure-sql-agent-memory` and
   `agent-framework-azure-sql-memory`, configure a GitHub trusted publisher:
   owner **mssql-connectors**, repository **mssql-agent-memory**, workflow filename
   **release.yml**, environment **pypi**. For a new project use PyPI's pending
   publisher registration; for an existing one use Manage -> Publishing. Pending
   registration does not reserve a project name. Configure TestPyPI separately
   if desired; it is a different trust configuration, not an automatic fallback.
6. On nuget.org -> Trusted Publishing create a policy for owner
   **mssql-connectors**, repository **mssql-agent-memory**, workflow filename
   **release.yml**, environment **nuget**. Select the actual NuGet account or
   organization owning the packages (not inferred from the GitHub identity).
   Limit scopes to `Azure.Sql.AgentMemory` and
   `Azure.Sql.AgentMemory.AgentFramework`, permitting new packages only if needed.
   Set the GitHub **nuget** environment variable **NUGET_USER** to the NuGet
   profile name, not an email. Confirm any pending/temporary policy is active.
   `NuGet/login` exchanges OIDC for a short-lived key; do not add a long-lived key.
7. After a separate authorized workflow change installs `.github/workflows/release.yml`
   on the default branch, leave repository variable **RELEASE_PUBLISH_ENABLED**
   unset/false. With owner approval, create an immutable version tag whose
   manifests match it and manually dispatch the workflow **on that tag**, leaving
   `confirm_publish=false`. This builds/checks artifacts without publishing.
   Inspect artifacts, package contents, metadata and current live evidence.
8. Only after all gates pass, set **RELEASE_PUBLISH_ENABLED=true**, dispatch on
   the same approved tag with `confirm_publish=true`, and obtain both environment
   approvals. This is a separate owner-authorized release operation, not part of
   this deliverable. Leave the variable false until then. No push/merge/tag event
   automatically invokes this draft; dispatching on main cannot pass the tag gate.

The broker's GitHub write identity is saurabh500 for this repository; that does
not establish ownership of a PyPI project or NuGet package. Never change identity
routing to solve package authorization problems. Do not expose credentials in
logs, PRs or artifacts. A partial publication is possible across registries:
stop, inventory published versions, and reconcile explicitly. Do not blindly
rerun, delete releases, overwrite versions, or hide conflicts with skip-duplicate.

## Draft: manual-only release.yml

Build jobs have no publishing permission. Only approved publishing jobs receive
`id-token: write`. Artifacts are downloaded from this run, not an arbitrary PR.
The user selects the tag in the dispatch UI; there is no unvalidated ref input.
Offline tests can skip SQL: environment approval must also verify separate live
evidence. This draft deliberately fails strict metadata checks until packaging
readiness is complete. It is not a promise of a successful release today.

```yaml
name: Release (manual, protected)
'on':
  workflow_dispatch:
    inputs:
      confirm_publish:
        description: Publish reviewed artifacts after environment approval
        required: true
        type: boolean
        default: false
permissions:
  contents: read
concurrency:
  group: release-${{ github.ref }}
  cancel-in-progress: false
jobs:
  build:
    if: github.repository == 'mssql-connectors/mssql-agent-memory' && github.ref_type == 'tag' && startsWith(github.ref_name, 'v')
    runs-on: ubuntu-latest
    outputs:
      version: ${{ steps.version.outputs.version }}
    steps:
      - uses: actions/checkout@v6
        with:
          persist-credentials: false
      - uses: actions/setup-python@v6
        with:
          python-version: '3.13'
      - uses: actions/setup-dotnet@v5
        with:
          dotnet-version: '10.0.x'
      - name: Verify tag and all package versions
        id: version
        env:
          RELEASE_TAG: ${{ github.ref_name }}
        run: |
          python - <<'PY'
          import os, re, tomllib
          from pathlib import Path
          import xml.etree.ElementTree as ET
          tag = os.environ['RELEASE_TAG']
          match = re.fullmatch(r'v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-(alpha|beta|rc)\.([1-9][0-9]*))?', tag)
          if not match:
              raise SystemExit('Unsupported release tag')
          major, minor, patch, stage, number = match.groups()
          base = f'{major}.{minor}.{patch}'
          suffix = {'alpha': 'a', 'beta': 'b', 'rc': 'rc'}
          py_version = base + (suffix[stage] + number if stage else '')
          versions = []
          for name in ('azure-sql-agent-memory', 'agent-framework-azure-sql-memory'):
              data = tomllib.loads(Path(f'python/{name}/pyproject.toml').read_text())['project']
              if data['version'] != py_version:
                  raise SystemExit(f'{name}: version does not match tag')
              versions.append(data)
          if 'mssql-python==1.19.0' not in versions[0]['dependencies']:
              raise SystemExit('Required driver pin changed')
          if f'azure-sql-agent-memory=={py_version}' not in versions[1]['dependencies']:
              raise SystemExit('Adapter/core versions differ')
          version = tag[1:]
          props = ET.parse('dotnet/Directory.Build.props')
          if props.findtext('./PropertyGroup/Version') != version:
              raise SystemExit('.NET version does not match tag')
          with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
              output.write(f'version={version}\n')
          PY
      - name: Install build and test dependencies
        run: |
          python -m pip install './python/azure-sql-agent-memory[test]' ./python/agent-framework-azure-sql-memory twine
          dotnet restore dotnet/Azure.Sql.AgentMemory.sln --locked-mode
      - name: Offline tests
        run: |
          python -m pytest -c python/pytest.ini python/tests -q --tb=short
          dotnet test dotnet/Azure.Sql.AgentMemory.sln -c Release --no-restore --verbosity minimal
      - name: Build and check distributions
        run: |
          python -m build python/azure-sql-agent-memory --outdir dist/python
          python -m build python/agent-framework-azure-sql-memory --outdir dist/python
          python -m twine check --strict dist/python/*
          dotnet pack dotnet/Azure.Sql.AgentMemory/Azure.Sql.AgentMemory.csproj -c Release --no-restore -o dist/nuget
          dotnet pack dotnet/Azure.Sql.AgentMemory.AgentFramework/Azure.Sql.AgentMemory.AgentFramework.csproj -c Release --no-restore -o dist/nuget
      - uses: actions/upload-artifact@v4
        with:
          name: python-distributions
          path: dist/python/*
          if-no-files-found: error
      - uses: actions/upload-artifact@v4
        with:
          name: nuget-distributions
          path: dist/nuget/*.nupkg
          if-no-files-found: error
  pypi:
    needs: build
    if: inputs.confirm_publish && vars.RELEASE_PUBLISH_ENABLED == 'true'
    runs-on: ubuntu-latest
    environment: pypi
    permissions:
      id-token: write
    steps:
      - uses: actions/download-artifact@v4
        with:
          name: python-distributions
          path: dist
      - uses: pypa/gh-action-pypi-publish@release/v1
        with:
          packages-dir: dist/
  nuget:
    needs: build
    if: inputs.confirm_publish && vars.RELEASE_PUBLISH_ENABLED == 'true'
    runs-on: ubuntu-latest
    environment: nuget
    permissions:
      id-token: write
    steps:
      - uses: actions/download-artifact@v4
        with:
          name: nuget-distributions
          path: dist
      - uses: actions/setup-dotnet@v5
        with:
          dotnet-version: '10.0.x'
      - uses: NuGet/login@v1
        id: login
        with:
          user: ${{ vars.NUGET_USER }}
      - name: Publish core, then adapter
        env:
          NUGET_API_KEY: ${{ steps.login.outputs.NUGET_API_KEY }}
          PACKAGE_VERSION: ${{ needs.build.outputs.version }}
        run: |
          dotnet nuget push "dist/Azure.Sql.AgentMemory.${PACKAGE_VERSION}.nupkg" --api-key "$NUGET_API_KEY" --source https://api.nuget.org/v3/index.json
          dotnet nuget push "dist/Azure.Sql.AgentMemory.AgentFramework.${PACKAGE_VERSION}.nupkg" --api-key "$NUGET_API_KEY" --source https://api.nuget.org/v3/index.json
```

## Draft: codeql.yml

CodeQL documents support for Python and C#. That is not proof that this
repository's .NET 10 build and dependency graph have been analyzed successfully.
An authorized maintainer must confirm GitHub Code Security availability for the
repository, Actions permissions, runner/network access, current CodeQL .NET 10
support, and choose advanced setup (avoid a conflicting default setup).
No SQL/model credentials are needed or should be supplied to analysis jobs.

```yaml
name: CodeQL
'on':
  push:
    branches: [main]
  pull_request:
    branches: [main]
  workflow_dispatch:
permissions:
  contents: read
jobs:
  analyze:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      security-events: write
      actions: read
    strategy:
      fail-fast: false
      matrix:
        include:
          - language: python
            build-mode: none
          - language: csharp
            build-mode: manual
    steps:
      - uses: actions/checkout@v6
        with:
          persist-credentials: false
      - uses: actions/setup-dotnet@v5
        if: matrix.language == 'csharp'
        with:
          dotnet-version: '10.0.x'
      - uses: github/codeql-action/init@v4
        with:
          languages: ${{ matrix.language }}
          build-mode: ${{ matrix.build-mode }}
      - name: Build C# for analysis
        if: matrix.language == 'csharp'
        run: |
          dotnet restore dotnet/Azure.Sql.AgentMemory.sln --locked-mode
          dotnet build dotnet/Azure.Sql.AgentMemory.sln -c Release --no-restore --disable-build-servers
          dotnet restore samples/dotnet/SqlMemory.Sample.csproj --locked-mode
          dotnet build samples/dotnet/SqlMemory.Sample.csproj -c Release --no-restore --disable-build-servers
      - uses: github/codeql-action/analyze@v4
        with:
          category: /language:${{ matrix.language }}
```

## Dependabot

`.github/dependabot.yml` covers both Python manifests, all four .NET project
locations (including tests/sample), and GitHub Actions. It intentionally ignores
version updates to `mssql-python` to preserve the mandatory 1.19.0 pin. Monitor
security advisories manually and escalate rather than silently changing drivers;
version-update ignores are not a replacement for security policy. Review package
lock changes and rerun relevant tests. No auto-merge is configured. The Actions
entry has no executable workflows to update yet and cannot update YAML embedded
in this Markdown file; it becomes useful after separate workflow activation.

## Primary references (consulted December 13, 2026)

- [PyPI trusted publisher configuration](https://docs.pypi.org/trusted-publishers/adding-a-publisher/)
- [PyPI pending publishers](https://docs.pypi.org/trusted-publishers/creating-a-project-through-oidc/)
- [NuGet trusted publishing, policy scopes and short-lived credentials](https://learn.microsoft.com/en-us/nuget/nuget-org/trusted-publishing)
- [CodeQL supported languages and setup](https://docs.github.com/en/code-security/concepts/code-scanning/codeql/codeql-code-scanning)

Unverified: workflow execution, environment enforcement, registry ownership,
trusted-publisher registration, package metadata/contents, publish authorization,
external model calls and fresh live SQL/.NET validation. No settings or trusted
publishers were created, and no publication was attempted.
