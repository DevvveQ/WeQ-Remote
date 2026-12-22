#!/usr/bin/env node
// 通过 QQ Bot 分片上传接口发送群聊文件附件（零依赖，需 Node 18+）。
// 无论文件是否超过 QQ 官方 5 MB base64 直传上限，统一走 upload_prepare 分片上传。

import { createHash } from 'node:crypto';
import { createReadStream, statSync, promises as fsPromises } from 'node:fs';
import * as https from 'node:https';
import { basename, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

export const TOKEN_URL = 'https://bots.qq.com/app/getAppAccessToken';
export const API_BASE = 'https://api.sgroup.qq.com';
export const FILE_TYPE_FILE = 4;
export const MAX_FILE_SIZE = 200 * 1024 * 1024;
export const MD5_10M_SIZE = 10_002_432;

function defaultSleep(ms) {
  return new Promise((resolvePromise) => setTimeout(resolvePromise, ms));
}

function parsePositiveInt(value) {
  if (typeof value === 'string' && /^\d+$/.test(value)) {
    const parsed = Number(value);
    return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : NaN;
  }
  return Number.isSafeInteger(value) && value > 0 ? value : NaN;
}

function sanitizeDetail(raw, secrets = []) {
  let detail = '';
  try {
    const parsed = JSON.parse(raw);
    const parts = [];
    if (parsed && (typeof parsed.code === 'number' || typeof parsed.code === 'string')) {
      parts.push(`code=${parsed.code}`);
    }
    if (parsed && typeof parsed.message === 'string' && parsed.message.trim()) {
      parts.push(`message=${parsed.message.trim()}`);
    }
    detail = parts.join(' ');
  } catch {
    detail = '';
  }
  detail = detail.replace(/https?:\/\/\S+/g, '[url]');
  for (const secret of secrets) {
    if (secret) {
      detail = detail.replaceAll(secret, '[redacted]');
    }
  }
  return detail.slice(0, 160);
}

function isRetryableError(err) {
  if (!err) return false;
  if (typeof err.status !== 'number') return true;
  if (err.status === 429 || err.status >= 500) return true;
  return err.code === 50015014 || err.code === '50015014';
}

function parseErrorCode(raw) {
  try {
    const parsed = JSON.parse(raw);
    return parsed?.code;
  } catch {
    return undefined;
  }
}

export async function withRetry(fn, { retries = 4, baseDelayMs = 1500, sleep = defaultSleep, log = console.log } = {}) {
  let lastErr;
  for (let i = 0; i <= retries; i++) {
    try {
      return await fn();
    } catch (err) {
      lastErr = err;
      if (i >= retries || !isRetryableError(err)) throw err;
      const delay = baseDelayMs * 2 ** i;
      log(`  Retry ${i + 1}/${retries} in ${delay}ms... (${String(err.message).slice(0, 80)})`);
      await sleep(delay);
    }
  }
  throw lastErr;
}

export function computeHashes(filePath, fileSize) {
  return new Promise((resolvePromise, reject) => {
    const md5h = createHash('md5');
    const sha1h = createHash('sha1');
    const m10h = createHash('md5');
    const needs10m = fileSize > MD5_10M_SIZE;
    let consumed = 0;

    createReadStream(filePath)
      .on('data', (raw) => {
        const buf = Buffer.isBuffer(raw) ? raw : Buffer.from(raw);
        md5h.update(buf);
        sha1h.update(buf);
        if (needs10m) {
          const rem = MD5_10M_SIZE - consumed;
          if (rem > 0) {
            m10h.update(rem >= buf.length ? buf : buf.subarray(0, rem));
          }
        }
        consumed += buf.length;
      })
      .on('end', () => {
        const md5 = md5h.digest('hex');
        resolvePromise({
          md5,
          sha1: sha1h.digest('hex'),
          md5_10m: needs10m ? m10h.digest('hex') : md5,
        });
      })
      .on('error', reject);
  });
}

async function readExact(handle, length, offset) {
  const buf = Buffer.alloc(length);
  let pos = 0;
  while (pos < length) {
    const { bytesRead } = await handle.read(buf, pos, length - pos, offset + pos);
    if (bytesRead <= 0) {
      throw new Error(`Unexpected EOF while reading upload part at offset ${offset + pos}`);
    }
    pos += bytesRead;
  }
  return buf;
}

export function putToCOS(url, data) {
  return new Promise((resolvePromise, reject) => {
    const parsed = new URL(url);
    if (parsed.protocol !== 'https:') {
      reject(new Error(`Refusing non-HTTPS upload URL protocol: ${parsed.protocol}`));
      return;
    }
    const req = https.request(parsed, {
      method: 'PUT',
      headers: { 'Content-Length': String(data.length) },
    }, (res) => {
      res.resume();
      res.on('end', () => {
        if (res.statusCode >= 200 && res.statusCode < 300) {
          resolvePromise();
        } else {
          const err = new Error(`COS PUT failed (${res.statusCode})`);
          err.status = res.statusCode;
          reject(err);
        }
      });
      res.on('error', reject);
    });
    req.on('error', () => reject(new Error('COS PUT network error')));
    req.end(data);
  });
}

async function apiFetch(fetchImpl, token, op, path, payload, secrets) {
  const res = await fetchImpl(`${API_BASE}${path}`, {
    method: 'POST',
    headers: {
      Authorization: `QQBot ${token}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify(payload),
  });
  const text = await res.text();
  if (!res.ok) {
    const detail = sanitizeDetail(text, secrets);
    const err = new Error(`${op} failed (${res.status})${detail ? `: ${detail}` : ''}`);
    err.status = res.status;
    err.code = parseErrorCode(text);
    throw err;
  }
  return JSON.parse(text);
}

async function getAccessToken(fetchImpl, appId, clientSecret) {
  const res = await fetchImpl(TOKEN_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ appId, clientSecret }),
  });
  const text = await res.text();
  if (!res.ok) {
    const detail = sanitizeDetail(text, [appId, clientSecret]);
    throw new Error(`Token fetch failed (${res.status})${detail ? `: ${detail}` : ''}`);
  }
  const data = JSON.parse(text);
  if (!data.access_token) {
    throw new Error('Token response missing access_token');
  }
  return data.access_token;
}

function validateFiles(filePaths) {
  if (!filePaths.length) {
    throw new Error('Must provide at least one file path to upload');
  }
  return filePaths.map((filePath) => {
    const stat = statSync(filePath);
    if (!stat.isFile()) {
      throw new Error(`Not a regular file: ${basename(filePath)}`);
    }
    if (stat.size <= 0) {
      throw new Error(`Refusing to upload empty file: ${basename(filePath)}`);
    }
    if (stat.size > MAX_FILE_SIZE) {
      throw new Error(
        `File "${basename(filePath)}" is ${(stat.size / 1024 / 1024).toFixed(1)} MiB, exceeding QQ API 200 MiB limit`,
      );
    }
    return { filePath, fileName: basename(filePath), fileSize: stat.size };
  });
}

function resolvePartBaseIndex(parts, fileName) {
  const seen = new Set();
  let minIndex = Infinity;
  for (const part of parts) {
    if (!Number.isInteger(part?.index) || part.index < 0 || seen.has(part.index)) {
      throw new Error(`Invalid upload part descriptor for ${fileName}`);
    }
    if (typeof part.presigned_url !== 'string' || !part.presigned_url) {
      throw new Error(`Missing presigned_url for part ${part.index} of ${fileName}`);
    }
    seen.add(part.index);
    if (part.index < minIndex) minIndex = part.index;
  }
  // QQ 官方文档定义 index 从 0 开始，部分现网环境及旧版实现返回从 1 开始的序号；
  // 偏移按最小序号对齐，回传 upload_part_finish 时保持原始 part.index。
  if (minIndex !== 0 && minIndex !== 1) {
    throw new Error(`Unexpected starting part index ${minIndex} for ${fileName}`);
  }
  return minIndex;
}

async function uploadAndSendOne({
  token,
  groupOpenid,
  secrets,
  file,
  fetchImpl,
  putChunk,
  sleep,
  log,
  retryOptions,
}) {
  const { filePath, fileName, fileSize } = file;
  log(`  ${fileName} (${(fileSize / 1024 / 1024).toFixed(2)} MiB) — strategy: chunked upload`);
  const hashes = await computeHashes(filePath, fileSize);
  const prep = await apiFetch(
    fetchImpl,
    token,
    'upload_prepare',
    `/v2/groups/${groupOpenid}/upload_prepare`,
    {
      file_type: FILE_TYPE_FILE,
      file_name: fileName,
      file_size: fileSize,
      md5: hashes.md5,
      sha1: hashes.sha1,
      md5_10m: hashes.md5_10m,
    },
    secrets,
  );

  let fileInfo = prep.file_info;
  if (!fileInfo) {
    const uploadId = prep.upload_id;
    const blockSize = parsePositiveInt(prep.block_size);
    const parts = prep.parts;
    if (!uploadId || !Number.isSafeInteger(blockSize) || !Array.isArray(parts) || !parts.length) {
      throw new Error(`Invalid upload_prepare response for ${fileName}`);
    }
    const baseIndex = resolvePartBaseIndex(parts, fileName);
    log(`  upload_id=${uploadId} parts=${parts.length} block=${(blockSize / 1024).toFixed(0)} KiB base_index=${baseIndex}`);

    const handle = await fsPromises.open(filePath, 'r');
    try {
      for (const part of parts) {
        const offset = (part.index - baseIndex) * blockSize;
        if (offset < 0 || offset >= fileSize) {
          throw new Error(`Upload part ${part.index} out of bounds for ${fileName}`);
        }
        const length = Math.min(blockSize, fileSize - offset);
        const buf = await readExact(handle, length, offset);
        await withRetry(
          () => putChunk(part.presigned_url, buf),
          { ...retryOptions, sleep, log },
        );
        const partMd5 = createHash('md5').update(buf).digest('hex');
        await withRetry(
          () => apiFetch(
            fetchImpl,
            token,
            'upload_part_finish',
            `/v2/groups/${groupOpenid}/upload_part_finish`,
            {
              upload_id: uploadId,
              part_index: part.index,
              block_size: length,
              md5: partMd5,
            },
            [...secrets, part.presigned_url],
          ),
          { ...retryOptions, sleep, log },
        );
        log(`  Part ${part.index} OK (${length} B)`);
      }
    } finally {
      await handle.close();
    }

    const done = await apiFetch(
      fetchImpl,
      token,
      'files',
      `/v2/groups/${groupOpenid}/files`,
      { upload_id: uploadId },
      secrets,
    );
    fileInfo = done.file_info;
  }

  if (!fileInfo) {
    throw new Error(`No file_info returned for ${fileName}`);
  }
  const sent = await apiFetch(
    fetchImpl,
    token,
    'messages',
    `/v2/groups/${groupOpenid}/messages`,
    {
      msg_type: 7,
      media: { file_info: fileInfo },
    },
    secrets,
  );
  log(`  File sent. id=${sent.id ?? 'unknown'}`);
  return sent;
}

export async function uploadAndSendFiles(filePaths, env = process.env, deps = {}) {
  const appId = env.QQ_APPID;
  const secret = env.QQ_SECRET;
  const groupOpenid = env.QQ_GROUP_OPENID;
  if (!appId || !secret || !groupOpenid) {
    throw new Error('Missing required env vars: QQ_APPID, QQ_SECRET, QQ_GROUP_OPENID');
  }

  const files = validateFiles(filePaths);
  const fetchImpl = deps.fetchImpl ?? fetch;
  const putChunk = deps.putChunk ?? putToCOS;
  const sleep = deps.sleep ?? defaultSleep;
  const log = deps.log ?? console.log;
  const retryOptions = deps.retryOptions ?? {};

  log('Fetching QQ Bot access token...');
  const token = await getAccessToken(fetchImpl, appId, secret);
  log('Token acquired.');

  const secrets = [appId, secret, groupOpenid, token];
  const results = [];
  for (const file of files) {
    results.push(await uploadAndSendOne({
      token,
      groupOpenid,
      secrets,
      file,
      fetchImpl,
      putChunk,
      sleep,
      log,
      retryOptions,
    }));
  }
  return results;
}

async function main() {
  await uploadAndSendFiles(process.argv.slice(2), process.env);
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  main().catch((err) => {
    console.error(`::error::${err.message}`);
    process.exit(1);
  });
}
