import { createHash } from 'node:crypto';

export const SIGN_PHRASE = 'I have read the CLA Document and I hereby sign the CLA.';
export const CLA_COMMENT_MARKER = '<!-- insightflo-cla-check -->';
export const STATUS_CONTEXT = 'CLA / signature';

const DEFAULT_BRANCH = 'cla-signatures';
const DEFAULT_PATH = 'signatures.json';
const DEFAULT_CONTACT = 'inflo@insightflo.si';

function emptyLedger() {
  return { version: 1, signatures: [] };
}

function isHttpStatus(error, status) {
  return error?.status === status || error?.response?.status === status;
}

function normalizeLogin(login) {
  return typeof login === 'string' ? login.trim().toLowerCase() : '';
}

function normalizeAllowlist(input) {
  const result = new Set();
  const add = (value) => {
    const normalized = normalizeLogin(value);
    if (normalized) result.add(normalized);
  };

  if (input instanceof Set) {
    for (const value of input) add(value);
  } else if (Array.isArray(input)) {
    for (const value of input) {
      if (typeof value === 'string') {
        for (const part of value.split(/[,\s]+/)) add(part);
      } else {
        add(value);
      }
    }
  } else if (typeof input === 'string') {
    for (const part of input.split(/[,\s]+/)) add(part);
  }
  return result;
}

function isBotUser(user) {
  const login = normalizeLogin(user?.login);
  const type = typeof user?.type === 'string' ? user.type.toLowerCase() : '';
  return type === 'bot' || login.endsWith('[bot]');
}

function normalizePrNumber(value) {
  const number = Number(value);
  return Number.isSafeInteger(number) && number > 0 ? number : null;
}

function normalizeShortSha(value) {
  if (typeof value !== 'string') return '';
  return value.trim().slice(0, 7);
}

function normalizeSignatureEntry(entry) {
  if (!entry || typeof entry !== 'object') return null;
  const id = normalizeUserId(entry.id);
  if (!id) return null;
  const normalized = { ...entry, id };
  if (typeof normalized.login !== 'string') normalized.login = '';
  if (!normalized.signedAt && normalized.signed_at) normalized.signedAt = normalized.signed_at;
  delete normalized.signed_at;
  return normalized;
}

function normalizeSignatureList(input) {
  if (!input) return [];
  const list = Array.isArray(input) ? input : [input];
  return list.map(normalizeSignatureEntry).filter(Boolean);
}

function normalizeLedger(input) {
  const source = Array.isArray(input) ? { signatures: input } : (input && typeof input === 'object' ? input : {});
  const entries = normalizeSignatureList(source.signatures);
  const byId = new Map();
  for (const entry of entries) {
    if (!byId.has(entry.id)) byId.set(entry.id, entry);
  }
  const version = Number.isSafeInteger(Number(source.version)) && Number(source.version) > 0
    ? Number(source.version)
    : 1;
  return {
    ...source,
    version,
    signatures: [...byId.values()].sort((a, b) => a.id - b.id),
  };
}

function sortKeys(value) {
  if (Array.isArray(value)) return value.map(sortKeys);
  if (!value || typeof value !== 'object') return value;
  return Object.fromEntries(
    Object.keys(value)
      .sort()
      .map((key) => [key, sortKeys(value[key])]),
  );
}

function stableStringify(value) {
  return JSON.stringify(sortKeys(value));
}

function serializeLedger(ledger) {
  return `${JSON.stringify(sortKeys(normalizeLedger(ledger)), null, 2)}\n`;
}

function ledgerContentFromResponse(data) {
  if (!data || Array.isArray(data) || typeof data.content !== 'string') {
    throw new Error('Unexpected getContent response for CLA signature ledger');
  }
  return Buffer.from(data.content.replace(/\r?\n/g, ''), 'base64').toString('utf8');
}

async function paginateAll(github, method, params) {
  if (typeof github.paginate === 'function') {
    return github.paginate(method, params);
  }
  const response = await method(params);
  return Array.isArray(response?.data) ? response.data : [];
}

function statusDescription(unsigned, unlinkedCommits) {
  const missing = [];
  if (unsigned.length) missing.push(`${unsigned.length} unsigned contributor${unsigned.length === 1 ? '' : 's'}`);
  if (unlinkedCommits.length) missing.push(`${unlinkedCommits.length} unlinked commit${unlinkedCommits.length === 1 ? '' : 's'}`);
  return missing.length ? `CLA required: ${missing.join(', ')}` : 'All contributors have signed the CLA';
}

export function parseClaMetadata(claText) {
  const text = typeof claText === 'string' ? claText : '';
  const match = text.match(/^\s*\*\*Version:\*\*\s*([^\s*]+)\s*$/im);
  return {
    version: match?.[1] || 'unknown',
    sha256: createHash('sha256').update(text, 'utf8').digest('hex'),
  };
}

export function isExactSignComment(body) {
  if (typeof body !== 'string') return false;
  const withoutPeriod = SIGN_PHRASE.endsWith('.') ? SIGN_PHRASE.slice(0, -1) : SIGN_PHRASE;
  for (const line of body.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith('>')) continue;
    if (trimmed === SIGN_PHRASE || trimmed === withoutPeriod) return true;
  }
  return false;
}

export function isRecheckComment(body) {
  return typeof body === 'string' && body.trim().toLowerCase() === 'recheck';
}

export function normalizeUserId(raw) {
  if (raw === null || raw === undefined || raw === '') return null;
  const id = Number(raw);
  return Number.isSafeInteger(id) && id > 0 ? id : null;
}

export function isExemptUser(user, allowlist = []) {
  if (!user || typeof user !== 'object') return false;
  if (isBotUser(user)) return true;
  const login = normalizeLogin(user.login);
  return Boolean(login) && normalizeAllowlist(allowlist).has(login);
}

export function collectPrContributors({ pr, commits = [], allowlist = [] } = {}) {
  const contributors = new Map();
  const unlinkedCommits = [];

  const consider = (user) => {
    const id = normalizeUserId(user?.id);
    if (!id || isExemptUser(user, allowlist)) return;
    if (!contributors.has(id)) {
      contributors.set(id, {
        id,
        login: typeof user.login === 'string' ? user.login : '',
        type: typeof user.type === 'string' ? user.type : 'User',
      });
    }
  };

  consider(pr?.user);
  for (const item of commits || []) {
    if (!item) continue;
    if (item.author == null) {
      const shortSha = normalizeShortSha(item.sha);
      if (shortSha) unlinkedCommits.push(shortSha);
      continue;
    }
    consider(item.author);
  }

  return {
    contributors: [...contributors.values()],
    unlinkedCommits,
  };
}

export function isContributorSigned(contributor, ledger) {
  const contributorId = normalizeUserId(contributor?.id);
  if (!contributorId) return false;
  const entries = Array.isArray(ledger) ? ledger : ledger?.signatures;
  if (!Array.isArray(entries)) return false;
  return entries.some((entry) => normalizeUserId(entry?.id) === contributorId);
}

export function mergeSignatures(ledger, additions = []) {
  const base = normalizeLedger(ledger);
  const byId = new Map(base.signatures.map((entry) => [entry.id, entry]));
  for (const addition of normalizeSignatureList(additions)) {
    if (!byId.has(addition.id)) {
      byId.set(addition.id, addition);
    } else {
      const current = byId.get(addition.id);
      byId.set(addition.id, { ...addition, ...current });
    }
  }
  return {
    ...base,
    signatures: [...byId.values()].sort((a, b) => a.id - b.id),
  };
}

export function renderClaComment({
  unsigned = [],
  unlinkedCommits = [],
  contactEmail = DEFAULT_CONTACT,
  claVersion = 'unknown',
  claSha256 = '',
  success = false,
} = {}) {
  const lines = [
    CLA_COMMENT_MARKER,
    '## CLA signature status',
    '',
  ];

  if (success || (unsigned.length === 0 && unlinkedCommits.length === 0)) {
    lines.push('All non-exempt contributors have a recorded CLA signature for this pull request.');
  } else {
    lines.push('The automated CLA check could not verify every contributor yet.');
    lines.push('');
    if (unsigned.length) {
      lines.push('### Unsigned contributors');
      for (const contributor of unsigned) {
        const login = typeof contributor?.login === 'string' && contributor.login ? contributor.login : `user-${contributor?.id}`;
        lines.push(`- @${login}: post \`${SIGN_PHRASE}\` exactly as a direct comment on this pull request.`);
      }
      lines.push('');
    }
    if (unlinkedCommits.length) {
      lines.push('### Commits not linked to GitHub accounts');
      for (const sha of unlinkedCommits.map(normalizeShortSha).filter(Boolean)) {
        lines.push(`- \`${sha}\`: link the commit email address to your GitHub account or amend the commit, then comment \`recheck\`.`);
      }
      lines.push('');
    }
    lines.push('Only the contributor can sign for their own work; comments from bystanders are ignored.');
    lines.push('');
  }

  lines.push(`CLA version: \`${claVersion}\``);
  if (claSha256) lines.push(`CLA SHA-256: \`${claSha256}\``);
  lines.push(`Questions or corporate CLA requests: [${contactEmail}](mailto:${contactEmail})`);
  return lines.join('\n');
}

export function findBotClaComment(comments = []) {
  const matches = (comments || []).filter((comment) => (
    normalizeLogin(comment?.user?.login) === 'github-actions[bot]'
    && typeof comment?.body === 'string'
    && comment.body.includes(CLA_COMMENT_MARKER)
  ));
  return matches.length ? matches[matches.length - 1] : null;
}

export async function loadLedgerFromBranch({
  github,
  owner,
  repo,
  branch = DEFAULT_BRANCH,
  path = DEFAULT_PATH,
} = {}) {
  try {
    const response = await github.rest.repos.getContent({ owner, repo, path, ref: branch });
    const text = ledgerContentFromResponse(response.data);
    const parsed = text.trim() ? JSON.parse(text) : {};
    return {
      exists: true,
      sha: response.data.sha || null,
      ledger: normalizeLedger(parsed),
      content: text,
    };
  } catch (error) {
    if (isHttpStatus(error, 404)) {
      return { exists: false, sha: null, ledger: emptyLedger(), content: '' };
    }
    throw error;
  }
}

export async function saveLedgerWithCas({
  github,
  owner,
  repo,
  branch = DEFAULT_BRANCH,
  path = DEFAULT_PATH,
  newSignatures,
  additions,
  signatures,
  message = 'Update CLA signatures',
  maxRetries = 5,
} = {}) {
  const incoming = normalizeSignatureList(newSignatures ?? additions ?? signatures ?? []);
  let lastError = null;

  for (let attempt = 0; attempt <= maxRetries; attempt += 1) {
    try {
      const response = await github.rest.repos.getContent({ owner, repo, path, ref: branch });
      const text = ledgerContentFromResponse(response.data);
      const current = normalizeLedger(text.trim() ? JSON.parse(text) : {});
      const merged = mergeSignatures(current, incoming);

      if (stableStringify(merged) === stableStringify(current)) {
        return { ledger: merged, sha: response.data.sha || null, unchanged: true, attempts: attempt + 1 };
      }

      const updateInput = {
        owner,
        repo,
        path,
        message,
        content: Buffer.from(serializeLedger(merged), 'utf8').toString('base64'),
        branch,
        sha: response.data.sha,
      };
      const result = await github.rest.repos.createOrUpdateFileContents(updateInput);
      return {
        ledger: merged,
        sha: result?.data?.content?.sha || null,
        commitSha: result?.data?.commit?.sha || null,
        unchanged: false,
        attempts: attempt + 1,
      };
    } catch (error) {
      if (!isHttpStatus(error, 404)) {
        if ((isHttpStatus(error, 409) || isHttpStatus(error, 422)) && attempt < maxRetries) {
          lastError = error;
          continue;
        }
        throw error;
      }

      let branchExists = false;
      try {
        await github.rest.git.getRef({ owner, repo, ref: `heads/${branch}` });
        branchExists = true;
      } catch (refError) {
        if (!isHttpStatus(refError, 404)) throw refError;
      }

      const merged = mergeSignatures(emptyLedger(), incoming);

      if (!branchExists) {
        const blob = await github.rest.git.createBlob({
          owner,
          repo,
          content: serializeLedger(merged),
          encoding: 'utf-8',
        });
        const tree = await github.rest.git.createTree({
          owner,
          repo,
          tree: [{ path, mode: '100644', type: 'blob', sha: blob.data.sha }],
        });
        const commit = await github.rest.git.createCommit({
          owner,
          repo,
          message,
          tree: tree.data.sha,
          parents: [],
        });
        try {
          await github.rest.git.createRef({
            owner,
            repo,
            ref: `refs/heads/${branch}`,
            sha: commit.data.sha,
          });
          return {
            ledger: merged,
            createdBranch: true,
            sha: blob.data.sha || null,
            commitSha: commit.data.sha || null,
            unchanged: false,
            attempts: attempt + 1,
          };
        } catch (createRefError) {
          if (isHttpStatus(createRefError, 422) && attempt < maxRetries) {
            lastError = createRefError;
            continue;
          }
          throw createRefError;
        }
      }

      try {
        const createInput = {
          owner,
          repo,
          path,
          message,
          content: Buffer.from(serializeLedger(merged), 'utf8').toString('base64'),
          branch,
        };
        const result = await github.rest.repos.createOrUpdateFileContents(createInput);
        return {
          ledger: merged,
          createdFile: true,
          sha: result?.data?.content?.sha || null,
          commitSha: result?.data?.commit?.sha || null,
          unchanged: false,
          attempts: attempt + 1,
        };
      } catch (createFileError) {
        if ((isHttpStatus(createFileError, 409) || isHttpStatus(createFileError, 422)) && attempt < maxRetries) {
          lastError = createFileError;
          continue;
        }
        throw createFileError;
      }
    }
  }

  const suffix = lastError?.message ? `: ${lastError.message}` : '';
  throw new Error(`Unable to update ${path} on ${branch} after ${maxRetries + 1} attempts${suffix}`);
}

export async function runClaCheck({
  github,
  context,
  core,
  claText,
  config = {},
} = {}) {
  const payload = context?.payload || {};
  const owner = context?.repo?.owner || payload.repository?.owner?.login;
  const repo = context?.repo?.repo || payload.repository?.name;
  const prNumber = normalizePrNumber(payload.pull_request?.number ?? payload.issue?.number);
  if (!owner || !repo || !prNumber) {
    throw new Error('CLA check requires repository owner/name and a pull request number');
  }

  const metadata = parseClaMetadata(claText);
  const contactEmail = config.contactEmail || process.env.CLA_CONTACT_EMAIL || DEFAULT_CONTACT;
  const signaturesBranch = config.signaturesBranch || process.env.CLA_SIGNATURES_BRANCH || DEFAULT_BRANCH;
  const signaturesPath = config.signaturesPath || process.env.CLA_SIGNATURES_PATH || DEFAULT_PATH;
  const allowlist = normalizeAllowlist(config.allowlist ?? process.env.CLA_ALLOWLIST ?? []);
  const ownerLogin = normalizeLogin(owner);
  if (ownerLogin) allowlist.add(ownerLogin);

  let pr = payload.pull_request || null;
  if (!pr) {
    const response = await github.rest.pulls.get({ owner, repo, pull_number: prNumber });
    pr = response.data;
  }

  const [commits, comments] = await Promise.all([
    paginateAll(github, github.rest.pulls.listCommits, { owner, repo, pull_number: prNumber, per_page: 100 }),
    paginateAll(github, github.rest.issues.listComments, { owner, repo, issue_number: prNumber, per_page: 100 }),
  ]);

  const { contributors, unlinkedCommits } = collectPrContributors({ pr, commits, allowlist });
  const loaded = await loadLedgerFromBranch({
    github,
    owner,
    repo,
    branch: signaturesBranch,
    path: signaturesPath,
  });
  let ledger = loaded.ledger;

  const contributorIds = new Set(contributors.map((contributor) => contributor.id));
  const discovered = [];
  const discoveredIds = new Set();
  for (const comment of comments || []) {
    if (!isExactSignComment(comment?.body)) continue;
    if (isBotUser(comment?.user)) continue;
    const signerId = normalizeUserId(comment?.user?.id);
    if (!signerId || !contributorIds.has(signerId) || discoveredIds.has(signerId)) continue;
    const contributor = contributors.find((item) => item.id === signerId);
    discoveredIds.add(signerId);
    discovered.push({
      id: signerId,
      login: typeof comment.user?.login === 'string' ? comment.user.login : contributor?.login || '',
      signedAt: comment.created_at || comment.updated_at || new Date().toISOString(),
      prNumber,
      claVersion: metadata.version,
      claSha256: metadata.sha256,
      commentId: comment.id ?? null,
      method: 'pr-comment',
    });
  }

  const newSignatures = discovered.filter((entry) => !isContributorSigned(entry, ledger));
  if (newSignatures.length) {
    const saved = await saveLedgerWithCas({
      github,
      owner,
      repo,
      branch: signaturesBranch,
      path: signaturesPath,
      newSignatures,
      message: `Record CLA signature${newSignatures.length === 1 ? '' : 's'} for PR #${prNumber}`,
    });
    ledger = saved.ledger || mergeSignatures(ledger, newSignatures);
  }

  const unsigned = contributors.filter((contributor) => !isContributorSigned(contributor, ledger));
  const success = unsigned.length === 0 && unlinkedCommits.length === 0;
  const state = success ? 'success' : 'failure';
  const headSha = pr?.head?.sha;
  if (!headSha) throw new Error('CLA check requires pull request head SHA');

  const commentBody = renderClaComment({
    unsigned,
    unlinkedCommits,
    contactEmail,
    claVersion: metadata.version,
    claSha256: metadata.sha256,
    success,
  });
  const botComment = findBotClaComment(comments || []);
  let action = 'none';

  if (success) {
    if (botComment) {
      await github.rest.issues.updateComment({
        owner,
        repo,
        comment_id: botComment.id,
        body: commentBody,
      });
      action = 'updated';
    }
  } else if (botComment) {
    await github.rest.issues.updateComment({
      owner,
      repo,
      comment_id: botComment.id,
      body: commentBody,
    });
    action = 'updated';
  } else {
    await github.rest.issues.createComment({
      owner,
      repo,
      issue_number: prNumber,
      body: commentBody,
    });
    action = 'created';
  }

  await github.rest.repos.createCommitStatus({
    owner,
    repo,
    sha: headSha,
    state,
    context: STATUS_CONTEXT,
    description: statusDescription(unsigned, unlinkedCommits),
  });

  if (core && typeof core.info === 'function') {
    core.info(`CLA check ${state}: ${statusDescription(unsigned, unlinkedCommits)}`);
  }

  return {
    state,
    success,
    contributors,
    unsigned,
    unlinkedCommits,
    ledger,
    commentAction: action,
    statusContext: STATUS_CONTEXT,
  };
}
