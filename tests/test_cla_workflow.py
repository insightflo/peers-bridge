#!/usr/bin/env python3
"""Regression tests for the unified CLA documents, workflow, and verification core."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
CLA_MODULE = REPO_ROOT / ".github" / "scripts" / "cla-core.mjs"
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "cla.yml"
SIGN_PHRASE = "I have read the CLA Document and I hereby sign the CLA."
CONTACT_EMAIL = "inflo@insightflo.si"

CHECKOUT_PIN = "actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09"
GITHUB_SCRIPT_PIN = "actions/github-script@ed597411d8f924073f98dfc5c65a23a2325f34cd"

NODE_PRELUDE = (
    "import assert from 'node:assert/strict';\n"
    f"const cla = await import({json.dumps(CLA_MODULE.as_uri())});\n"
    "const {\n"
    "  SIGN_PHRASE, CLA_COMMENT_MARKER, STATUS_CONTEXT, parseClaMetadata,\n"
    "  isExactSignComment, isRecheckComment, normalizeUserId, isExemptUser,\n"
    "  collectPrContributors, isContributorSigned, mergeSignatures, renderClaComment,\n"
    "  findBotClaComment, loadLedgerFromBranch, saveLedgerWithCas, runClaCheck,\n"
    "} = cla;\n"
    "function err(status) { const error = new Error('HTTP ' + status); error.status = status; return error; }\n"
    "function b64obj(value) { return Buffer.from(JSON.stringify(value), 'utf8').toString('base64'); }\n"
)


def read(rel: str) -> str:
    return (REPO_ROOT / rel).read_text(encoding="utf-8")


def run_node(body: str) -> str:
    node_bin = shutil.which("node")
    if not node_bin:
        raise AssertionError("node binary is required for cla-core.mjs tests")
    proc = subprocess.run(
        [node_bin, "--input-type=module", "-e", NODE_PRELUDE + body],
        capture_output=True,
        text=True,
        encoding="utf-8",
        check=False,
    )
    if proc.returncode != 0:
        raise AssertionError(
            f"node CLA test failed ({proc.returncode})\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
        )
    return proc.stdout


def extract_block_scalar(text: str, key: str) -> str:
    lines = text.splitlines()
    for index, line in enumerate(lines):
        match = re.match(rf"^(\s*){re.escape(key)}:\s*\|\s*$", line)
        if not match:
            continue
        base_indent = len(match.group(1))
        collected: list[str] = []
        for following in lines[index + 1 :]:
            if following.strip():
                indent = len(following) - len(following.lstrip(" "))
                if indent <= base_indent:
                    break
            collected.append(following)
        return "\n".join(collected)
    raise AssertionError(f"Could not find block scalar {key!r}")


class ClaDocumentTests(unittest.TestCase):
    def test_document_parity_and_contact_integrity(self) -> None:
        cla = read("CLA.md")
        commercial = read("LICENSE-COMMERCIAL.md")
        contributing = read("CONTRIBUTING.md")
        security = read("SECURITY.md")
        readme_en = read("README.md")
        readme_ko = read("README.ko.md")

        for marker in (
            "**Version:** 1.0",
            "**Project:** peers-bridge (https://github.com/insightflo/peers-bridge)",
            "**Maintainer:** InsightFlo",
            "**English** | **[한국어 요약](#한국어-요약)**",
            "successors and assigns",
            "moral rights (including 저작인격권)",
            "AGPL-3.0-only",
            "commercial or proprietary license",
            "Patent Retaliation",
            "direct or contributory patent infringement",
            "TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A PARTICULAR PURPOSE",
            "comment on your first pull request",
            SIGN_PHRASE,
            "prospectively only to future Contributions",
            "`cla-signatures` branch",
            "[CCLA]",
            "## 한국어 요약",
            CONTACT_EMAIL,
        ):
            self.assertIn(marker, cla)

        for marker in (
            "# peers-bridge Commercial License",
            "GNU AGPL-3.0 (`AGPL-3.0-only`)",
            "closed-source redistribution",
            "`peers` CLI, hub broker, dashboard, mobile app, or bridges",
            "v0.2.0` (`d04248a`, 2026-12-05)",
            "no retroactive relicensing",
            "external contributions merged prior to adoption of the Contributor License Agreement",
            "claude-peers-mcp",
            "THIRD_PARTY_LICENSES.md",
            "[Commercial License] peers-bridge",
            "https://github.com/insightflo/peers-bridge",
            "## 상용 라이선스 안내",
            "Copyright 2026 InsightFlo",
            CONTACT_EMAIL,
        ):
            self.assertIn(marker, commercial)

        for rel, text in (
            ("CLA.md", cla),
            ("LICENSE-COMMERCIAL.md", commercial),
            ("CONTRIBUTING.md", contributing),
            ("SECURITY.md", security),
            ("README.md", readme_en),
            ("README.ko.md", readme_ko),
        ):
            self.assertIn(CONTACT_EMAIL, text, f"{rel} must use the canonical contact email")
            self.assertNotIn("insightflo@gmail.com", text, f"{rel} still uses the legacy Gmail address")

        self.assertIn("CLA / signature", contributing)
        self.assertIn("LICENSE-COMMERCIAL.md", contributing)
        self.assertIn("LICENSE-COMMERCIAL.md", readme_en)
        self.assertIn("LICENSE-COMMERCIAL.md", readme_ko)
        self.assertGreaterEqual(
            cla.count(SIGN_PHRASE),
            2,
            "CLA should contain the canonical exact sign-off phrase in English and Korean guidance",
        )

    def test_pr_template_does_not_count_as_signed(self) -> None:
        template = read(".github/pull_request_template.md")
        self.assertIn("- [ ] I have read [CLA.md]", template)
        self.assertIn("https://github.com/insightflo/peers-bridge/blob/main/CLA.md", template)
        self.assertIn("https://github.com/insightflo/peers-bridge/blob/main/LICENSE", template)
        self.assertIn("https://github.com/insightflo/peers-bridge/blob/main/LICENSE-COMMERCIAL.md", template)
        self.assertIn(f"`{SIGN_PHRASE}`", template)
        self.assertIn("[CCLA]", template)
        self.assertIn(CONTACT_EMAIL, template)
        self.assertNotRegex(template, rf"(?m)^{re.escape(SIGN_PHRASE)}\s*$")

        encoded_template = json.dumps(template)
        run_node(
            f"""
const template = {encoded_template};
assert.equal(isExactSignComment(template), false, 'raw PR template must not satisfy the exact sign-comment check');
"""
        )


class ClaWorkflowStaticTests(unittest.TestCase):
    def test_security_invariants_without_pyyaml_on_key_ambiguity(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        top_level_keys = {
            match.group(1)
            for match in re.finditer(r"(?m)^([A-Za-z_][A-Za-z0-9_-]*):(?:\s|$)", text)
        }
        self.assertIn("name", top_level_keys)
        self.assertIn("on", top_level_keys)
        self.assertIn("permissions", top_level_keys)
        self.assertIn("jobs", top_level_keys)
        self.assertNotIn("concurrency", top_level_keys, "workflow-level global concurrency is forbidden")

        self.assertIn("name: CLA Check", text)
        self.assertIn("pull_request_target:", text)
        self.assertIn("issue_comment:", text)
        self.assertIn("opened, reopened, synchronize", text)
        self.assertIn("contents: write", text)
        self.assertIn("pull-requests: write", text)
        self.assertIn("issues: write", text)
        self.assertIn("statuses: write", text)
        self.assertIn("group: cla-${{ github.event.pull_request.number || github.event.issue.number }}", text)
        self.assertIn("cancel-in-progress: false", text)

        uses = re.findall(r"(?m)^\s*uses:\s*([^\s#]+)", text)
        self.assertEqual(uses, [CHECKOUT_PIN, GITHUB_SCRIPT_PIN])
        for action in uses:
            self.assertRegex(action, r"^actions/(checkout|github-script)@[0-9a-f]{40}$")

        self.assertIn("ref: ${{ github.event.repository.default_branch }}", text)
        self.assertIn("persist-credentials: false", text)
        self.assertIn("sparse-checkout-cone-mode: false", text)
        self.assertIn("sparse-checkout: |", text)
        self.assertIn("CLA.md\n", text)
        self.assertIn(".github/scripts/cla-core.mjs", text)
        self.assertNotIn("pull_request.head", text)
        self.assertNotRegex(text, r"refs/pull/|github\.event\.pull_request\.head")

    def test_script_loading_and_expression_injection_invariants(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        script = extract_block_scalar(text, "script")
        self.assertNotIn("${{ github.event.", script)
        self.assertIn("pathToFileURL", script)
        self.assertIn("GITHUB_WORKSPACE", script)
        self.assertIn("path.join(workspace, '.github/scripts/cla-core.mjs')", script)
        self.assertIn("path.join(workspace, 'CLA.md')", script)
        self.assertNotIn("import('./", script)
        self.assertNotIn("import(\"./", script)
        self.assertIn("runClaCheck({ github, context, core, claText, config })", script)


class ClaCoreUnitTests(unittest.TestCase):
    def test_comment_user_and_id_helpers(self) -> None:
        run_node(
            r"""
assert.equal(SIGN_PHRASE, 'I have read the CLA Document and I hereby sign the CLA.');
assert.equal(STATUS_CONTEXT, 'CLA / signature');
assert.equal(isExactSignComment(SIGN_PHRASE), true);
assert.equal(isExactSignComment('before\n  ' + SIGN_PHRASE + '  \nafter'), true);
assert.equal(isExactSignComment(SIGN_PHRASE.slice(0, -1)), true, 'trailing period is optional');
assert.equal(isExactSignComment('> ' + SIGN_PHRASE), false, 'markdown quote must be ignored');
assert.equal(isExactSignComment('prefix ' + SIGN_PHRASE), false, 'substring must not count');
assert.equal(isExactSignComment('`' + SIGN_PHRASE + '`'), false, 'inline code must not count');
assert.equal(isExactSignComment('recheck'), false);
assert.equal(isRecheckComment(' ReChEcK\n'), true);
assert.equal(isRecheckComment('please recheck'), false);

assert.equal(normalizeUserId('123'), 123);
assert.equal(normalizeUserId(123), 123);
assert.equal(normalizeUserId('0'), null);
assert.equal(normalizeUserId('-1'), null);
assert.equal(normalizeUserId('12x'), null);
assert.equal(normalizeUserId(null), null);

const allowlist = ['insightflo'];
assert.equal(isExemptUser({ login: 'insightflo', type: 'User' }, allowlist), true);
assert.equal(isExemptUser({ login: 'dependabot[bot]', type: 'User' }, allowlist), true);
assert.equal(isExemptUser({ login: 'external', type: 'Bot' }, allowlist), true);
assert.equal(isExemptUser({ login: 'external', type: 'User' }, allowlist), false);
"""
        )

    def test_contributor_collection_signatures_and_bot_comment_lookup(self) -> None:
        run_node(
            r"""
const author = { id: '100', login: 'author', type: 'User' };
const pr = { user: author };
const commits = [
  {
    sha: 'aaaaaaa1111111',
    author,
    commit: { author: { id: 999, name: 'Wrong Git Author', email: 'wrong@example.com' } },
  },
  {
    sha: 'bbbbbbb2222222',
    author: null,
    commit: { author: { name: 'Unlinked Person', email: 'leak@example.com' } },
  },
  { sha: 'ccccccc3333333', author: { id: 200, login: 'second', type: 'User' } },
  { sha: 'ddddddd4444444', author: { id: '200', login: 'second-renamed', type: 'User' } },
  { sha: 'eeeeeee5555555', author: { id: 1, login: 'insightflo', type: 'User' } },
];
const collected = collectPrContributors({ pr, commits, allowlist: ['insightflo'] });
assert.deepEqual(collected.contributors.map((entry) => entry.id), [100, 200]);
assert.deepEqual(collected.unlinkedCommits, ['bbbbbbb']);
assert.equal(JSON.stringify(collected).includes('leak@example.com'), false);
assert.equal(JSON.stringify(collected).includes('wrong@example.com'), false);

const ledger = { version: 1, signatures: [{ id: '100', login: 'author-old-name' }] };
assert.equal(isContributorSigned({ id: 100, login: 'author' }, ledger), true);
assert.equal(isContributorSigned({ id: '100', login: 'author' }, ledger), true);
assert.equal(isContributorSigned({ id: 101, login: 'author-old-name' }, ledger), false, 'same login with a different numeric ID must not inherit a signature');

const merged = mergeSignatures(ledger, [{ id: '100', login: 'duplicate' }, { id: 200, login: 'second' }]);
assert.equal(merged.signatures.length, 2);
assert.equal(merged.signatures[0].login, 'author-old-name', 'existing ledger entry wins idempotently');
assert.equal(merged.signatures[1].id, 200);

const spoof = { id: 10, body: CLA_COMMENT_MARKER, user: { login: 'attacker', type: 'User' } };
const bot = { id: 11, body: 'prefix ' + CLA_COMMENT_MARKER, user: { login: 'github-actions[bot]', type: 'Bot' } };
assert.equal(findBotClaComment([spoof, bot])?.id, 11);
assert.equal(findBotClaComment([spoof]), null);
"""
        )


class ClaCoreCasTests(unittest.TestCase):
    def test_create_ref_422_race_falls_back_to_existing_branch_file_creation(self) -> None:
        run_node(
            r"""
const incoming = [{ id: 100, login: 'author', signedAt: '2026-12-10T00:00:00Z', prNumber: 1, claVersion: '1.0', claSha256: 'abc' }];
let createRefCalls = 0;
const createOrUpdateCalls = [];
const github = {
  rest: {
    repos: {
      getContent: async () => { throw err(404); },
      createOrUpdateFileContents: async (input) => {
        createOrUpdateCalls.push(input);
        return { data: { content: { sha: 'file-sha' }, commit: { sha: 'file-commit' } } };
      },
    },
    git: {
      getRef: async () => {
        if (createRefCalls === 0) throw err(404);
        return { data: { object: { sha: 'branch-sha' } } };
      },
      createBlob: async () => ({ data: { sha: 'blob-sha' } }),
      createTree: async () => ({ data: { sha: 'tree-sha' } }),
      createCommit: async () => ({ data: { sha: 'orphan-commit' } }),
      createRef: async () => { createRefCalls += 1; throw err(422); },
    },
  },
};
const result = await saveLedgerWithCas({
  github, owner: 'insightflo', repo: 'peers-bridge', newSignatures: incoming,
});
assert.equal(createRefCalls, 1);
assert.equal(createOrUpdateCalls.length, 1);
assert.equal(Object.hasOwn(createOrUpdateCalls[0], 'sha'), false, 'missing file on existing branch must be created without sha');
assert.equal(result.ledger.signatures[0].id, 100);
"""
        )

    def test_existing_branch_missing_file_creates_without_sha(self) -> None:
        run_node(
            r"""
const createOrUpdateCalls = [];
const github = {
  rest: {
    repos: {
      getContent: async () => { throw err(404); },
      createOrUpdateFileContents: async (input) => {
        createOrUpdateCalls.push(input);
        return { data: { content: { sha: 'new-file-sha' }, commit: { sha: 'new-commit' } } };
      },
    },
    git: {
      getRef: async () => ({ data: { object: { sha: 'branch-exists' } } }),
      createBlob: async () => { throw new Error('createBlob must not be used when branch exists'); },
      createTree: async () => { throw new Error('createTree must not be used when branch exists'); },
      createCommit: async () => { throw new Error('createCommit must not be used when branch exists'); },
      createRef: async () => { throw new Error('createRef must not be used when branch exists'); },
    },
  },
};
const result = await saveLedgerWithCas({
  github,
  owner: 'insightflo',
  repo: 'peers-bridge',
  newSignatures: [{ id: 100, login: 'author' }],
});
assert.equal(createOrUpdateCalls.length, 1);
assert.equal(Object.hasOwn(createOrUpdateCalls[0], 'sha'), false);
assert.equal(result.createdFile, true);
"""
        )

    def test_create_or_update_409_reloads_and_retries_cas(self) -> None:
        run_node(
            r"""
const incoming = [{ id: 100, login: 'author', signedAt: '2026-12-10T00:00:00Z' }];
let getContentCalls = 0;
const updateCalls = [];
const github = {
  rest: {
    repos: {
      getContent: async () => {
        getContentCalls += 1;
        return {
          data: {
            sha: getContentCalls === 1 ? 'sha-old' : 'sha-reloaded',
            content: b64obj({ version: 1, signatures: [] }),
          },
        };
      },
      createOrUpdateFileContents: async (input) => {
        updateCalls.push(input);
        if (updateCalls.length === 1) throw err(409);
        return { data: { content: { sha: 'sha-written' }, commit: { sha: 'commit-written' } } };
      },
    },
    git: {
      getRef: async () => ({ data: {} }),
      createBlob: async () => { throw new Error('not needed'); },
      createTree: async () => { throw new Error('not needed'); },
      createCommit: async () => { throw new Error('not needed'); },
      createRef: async () => { throw new Error('not needed'); },
    },
  },
};
const result = await saveLedgerWithCas({
  github, owner: 'insightflo', repo: 'peers-bridge', newSignatures: incoming,
});
assert.equal(getContentCalls, 2);
assert.equal(updateCalls.length, 2);
assert.equal(updateCalls[0].sha, 'sha-old');
assert.equal(updateCalls[1].sha, 'sha-reloaded');
assert.equal(result.ledger.signatures[0].id, 100);
"""
        )


class ClaCoreIntegrationTests(unittest.TestCase):
    def test_full_mocked_run_cla_check_scenarios(self) -> None:
        run_node(
            r"""
const CLA_TEXT = '# CLA\n\n**Version:** 1.0\n';

function makeCore() {
  const failed = [];
  return {
    failed,
    core: {
      info: () => {},
      warning: () => {},
      setFailed: (message) => failed.push(String(message)),
    },
  };
}

function prContext(pr) {
  return {
    repo: { owner: 'insightflo', repo: 'peers-bridge' },
    payload: {
      pull_request: pr,
      repository: { owner: { login: 'insightflo' }, name: 'peers-bridge' },
    },
  };
}

function issueCommentContext(number, comment) {
  return {
    repo: { owner: 'insightflo', repo: 'peers-bridge' },
    payload: {
      issue: { number, pull_request: { url: 'https://api.github.com/pr' } },
      comment,
      repository: { owner: { login: 'insightflo' }, name: 'peers-bridge' },
    },
  };
}

function makeHarness({ pr, commits = [], comments = [], ledger = null, branchExists = true }) {
  const state = {
    ledger,
    ledgerSha: ledger ? 'ledger-sha-initial' : null,
    branchCreated: false,
    statuses: [],
    createdComments: [],
    updatedComments: [],
    fileWrites: [],
    refs: [],
    blobs: [],
  };
  const rest = {};
  rest.pulls = {
    get: async ({ pull_number }) => {
      assert.equal(pull_number, pr.number);
      return { data: pr };
    },
    listCommits: async () => ({ data: commits }),
  };
  rest.issues = {
    listComments: async () => ({ data: comments }),
    createComment: async (input) => {
      state.createdComments.push(input);
      return { data: { id: 900 + state.createdComments.length } };
    },
    updateComment: async (input) => {
      state.updatedComments.push(input);
      return { data: { id: input.comment_id } };
    },
  };
  rest.repos = {
    getContent: async () => {
      if (!state.ledger) throw err(404);
      return { data: { sha: state.ledgerSha, content: b64obj(state.ledger) } };
    },
    createOrUpdateFileContents: async (input) => {
      state.fileWrites.push(input);
      state.ledger = JSON.parse(Buffer.from(input.content, 'base64').toString('utf8'));
      state.ledgerSha = 'ledger-sha-' + state.fileWrites.length;
      return { data: { content: { sha: state.ledgerSha }, commit: { sha: 'write-commit' } } };
    },
    createCommitStatus: async (input) => {
      state.statuses.push(input);
      return { data: {} };
    },
  };
  rest.git = {
    getRef: async () => {
      if (branchExists || state.branchCreated) return { data: { object: { sha: 'branch-sha' } } };
      throw err(404);
    },
    createBlob: async (input) => {
      state.blobs.push(input);
      state.ledger = JSON.parse(input.content);
      return { data: { sha: 'blob-sha' } };
    },
    createTree: async () => ({ data: { sha: 'tree-sha' } }),
    createCommit: async () => ({ data: { sha: 'orphan-commit-sha' } }),
    createRef: async (input) => {
      state.refs.push(input);
      state.branchCreated = true;
      return { data: {} };
    },
  };
  const github = {
    rest,
    paginate: async (method) => {
      if (method === rest.pulls.listCommits) return commits;
      if (method === rest.issues.listComments) return comments;
      throw new Error('unexpected paginate target');
    },
  };
  return { github, state };
}

function makePr(number, user, sha) {
  return { number, user, head: { sha } };
}

const externalUser = { id: 100, login: 'external-author', type: 'User' };

{
  const pr = makePr(1, { id: 1, login: 'insightflo', type: 'User' }, 'internal-head');
  const harness = makeHarness({
    pr,
    commits: [{ sha: '111111111111', author: pr.user }],
    comments: [],
  });
  const { core, failed } = makeCore();
  const result = await runClaCheck({
    github: harness.github,
    context: prContext(pr),
    core,
    claText: CLA_TEXT,
    config: { allowlist: 'insightflo' },
  });
  assert.equal(result.state, 'success');
  assert.equal(harness.state.statuses.at(-1).state, 'success');
  assert.equal(harness.state.createdComments.length + harness.state.updatedComments.length, 0, 'internal/signed PRs must have zero comment noise');
  assert.equal(failed.length, 0, 'core.setFailed must never be used for verdicts');
}

{
  const pr = makePr(2, externalUser, 'external-head');
  const commits = [
    { sha: 'aaaaaaa1111111', author: externalUser, commit: { author: { email: 'linked@example.com' } } },
    { sha: 'abcdef1234567890', author: null, commit: { author: { email: 'unlinked-secret@example.com' } } },
  ];
  const harness = makeHarness({ pr, commits, comments: [] });
  const { core, failed } = makeCore();
  const result = await runClaCheck({
    github: harness.github,
    context: prContext(pr),
    core,
    claText: CLA_TEXT,
    config: { allowlist: 'insightflo' },
  });
  assert.equal(result.state, 'failure');
  assert.equal(harness.state.statuses.at(-1).state, 'failure');
  assert.equal(harness.state.createdComments.length, 1);
  const body = harness.state.createdComments[0].body;
  assert.equal(body.includes('abcdef1'), true, 'bot comment must include the short unlinked SHA');
  assert.equal(body.includes('unlinked-secret@example.com'), false, 'bot comment must never echo commit email PII');
  assert.equal(body.includes('@external-author'), true);
  assert.equal(failed.length, 0);
}

{
  const pr = makePr(3, externalUser, 'bystander-head');
  const comments = [{
    id: 21,
    body: SIGN_PHRASE,
    created_at: '2026-12-10T01:00:00Z',
    user: { id: 200, login: 'bystander', type: 'User' },
  }];
  const harness = makeHarness({
    pr,
    commits: [{ sha: 'bbbbbbb1111111', author: externalUser }],
    comments,
  });
  const { core, failed } = makeCore();
  const result = await runClaCheck({
    github: harness.github,
    context: prContext(pr),
    core,
    claText: CLA_TEXT,
    config: { allowlist: 'insightflo' },
  });
  assert.equal(result.state, 'failure', 'a bystander must never sign on behalf of the PR author');
  assert.equal(harness.state.fileWrites.length + harness.state.refs.length, 0, 'spoofed signature must not be persisted');
  assert.equal(failed.length, 0);
}

{
  const pr = makePr(4, externalUser, 'recheck-head');
  const botComment = {
    id: 55,
    body: CLA_COMMENT_MARKER + '\nold status',
    user: { id: 999, login: 'github-actions[bot]', type: 'Bot' },
  };
  const spoofedMarker = {
    id: 54,
    body: CLA_COMMENT_MARKER + '\nspoofed status',
    user: { id: 200, login: 'attacker', type: 'User' },
  };
  const signComment = {
    id: 56,
    body: 'Thanks!\n' + SIGN_PHRASE + '\n',
    created_at: '2026-12-10T02:00:00Z',
    user: externalUser,
  };
  const recheckComment = {
    id: 57,
    body: 'recheck',
    created_at: '2026-12-10T02:01:00Z',
    user: externalUser,
  };
  const harness = makeHarness({
    pr,
    commits: [{ sha: 'ccccccc1111111', author: externalUser }],
    comments: [botComment, spoofedMarker, signComment, recheckComment],
    ledger: null,
    branchExists: false,
  });
  const { core, failed } = makeCore();
  const result = await runClaCheck({
    github: harness.github,
    context: issueCommentContext(4, recheckComment),
    core,
    claText: CLA_TEXT,
    config: { allowlist: 'insightflo' },
  });
  assert.equal(result.state, 'success', 'recheck must rescan comments and recover a dropped sign-comment run');
  assert.equal(harness.state.refs.length, 1, 'first signature must create the orphan cla-signatures branch');
  assert.equal(harness.state.refs[0].ref, 'refs/heads/cla-signatures');
  assert.equal(harness.state.ledger.signatures.length, 1);
  assert.equal(harness.state.ledger.signatures[0].id, 100);
  assert.equal(harness.state.ledger.signatures[0].prNumber, 4);
  assert.equal(harness.state.ledger.signatures[0].claVersion, '1.0');
  assert.equal(harness.state.updatedComments.length, 1);
  assert.equal(harness.state.updatedComments[0].comment_id, 55, 'only the real github-actions[bot] marker comment may be updated');
  assert.equal(harness.state.createdComments.length, 0);
  assert.equal(harness.state.statuses.at(-1).state, 'success');
  assert.equal(failed.length, 0);
}

{
  const priorLedger = {
    version: 1,
    signatures: [{
      id: 100,
      login: 'external-author-old-login',
      signedAt: '2026-12-10T02:00:00Z',
      prNumber: 4,
      claVersion: '1.0',
      claSha256: 'prior-sha',
    }],
  };
  const renamedUser = { id: 100, login: 'renamed-author', type: 'User' };
  const pr = makePr(5, renamedUser, 'renamed-head');
  const harness = makeHarness({
    pr,
    commits: [{ sha: 'ddddddd1111111', author: renamedUser }],
    comments: [],
    ledger: priorLedger,
    branchExists: true,
  });
  const { core, failed } = makeCore();
  const result = await runClaCheck({
    github: harness.github,
    context: prContext(pr),
    core,
    claText: CLA_TEXT,
    config: { allowlist: 'insightflo' },
  });
  assert.equal(result.state, 'success', 'same numeric user ID must survive a username rename');
  assert.equal(harness.state.createdComments.length + harness.state.updatedComments.length, 0);
  assert.equal(harness.state.statuses.at(-1).state, 'success');
  assert.equal(failed.length, 0);
}
"""
        )


if __name__ == "__main__":
    unittest.main()
