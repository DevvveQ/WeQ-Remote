import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / '.github/workflows/release.yml'
UPLOAD_SCRIPT = ROOT / 'scripts/qq_upload_files.mjs'


class QqNotifyWorkflowTests(unittest.TestCase):
    def test_release_workflow_keeps_action_text_only_and_uses_chunked_script(self):
        text = WORKFLOW.read_text()
        self.assertRegex(text, r'H3CoF6/qq-notify-action@[0-9a-f]{40}')
        notify_step = text.split('- name: Send QQ notification', 1)[1].split('- name: ', 1)[0]
        self.assertNotIn('file_path:', notify_step)
        self.assertNotIn('file_name:', notify_step)
        self.assertNotIn('file_type:', notify_step)
        self.assertIn('message: ${{ steps.prep.outputs.message }}', notify_step)
        self.assertIn('keyboard: ${{ steps.prep.outputs.keyboard }}', notify_step)

        upload_step = text.split('- name: Pack and upload APK and IPA zips via chunked QQ upload', 1)[1]
        self.assertIn('zip -j -0 -q "$apk_zip"', upload_step)
        self.assertIn('zip -j -0 -q "$ipa_zip"', upload_step)
        self.assertIn('node scripts/qq_upload_files.mjs "$apk_zip" "$ipa_zip"', upload_step)

    def test_prepare_step_emits_valid_qq_keyboard_json_and_message(self):
        text = WORKFLOW.read_text()
        section = text.split('- name: Prepare message and keyboard', 1)[1].split('- name: Send QQ notification', 1)[0]
        run_block = textwrap.dedent(section.split('run: |\n', 1)[1])

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ver = '1.1.2'
            tag = f'v{ver}'
            assets = root / 'release-assets'
            assets.mkdir()
            (assets / f'weq-remote-{ver}-android-arm64.apk').write_bytes(b'apk')
            (assets / f'weq-remote-{ver}-ios-arm64-unsigned.ipa').write_bytes(b'ipa')
            notes = root / 'docs/releases' / f'{ver}.md'
            notes.parent.mkdir(parents=True)
            notes.write_text('# WeQ Remote 1.1.2\n\n- Synthetic release item\nMSG_EOF\n- After marker\n')
            github_output = root / 'github_output.txt'
            github_output.write_text('')

            env = dict(os.environ,
                       TAG=tag,
                       GH_REPO='DevvveQ/WeQ-Remote',
                       RUNNER_TEMP=str(root),
                       GITHUB_OUTPUT=str(github_output))
            result = subprocess.run(['bash', '-c', run_block], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

            outputs = {}
            lines = github_output.read_text().splitlines()
            i = 0
            while i < len(lines):
                key, delim = lines[i].split('<<', 1)
                i += 1
                body = []
                while lines[i] != delim:
                    body.append(lines[i])
                    i += 1
                outputs[key] = '\n'.join(body)
                i += 1

            self.assertEqual(set(outputs), {'message', 'keyboard'})
            self.assertIn('## WeQ Remote 1.1.2 发布', outputs['message'])
            self.assertIn('MSG_EOF', outputs['message'])
            self.assertIn('- After marker', outputs['message'])
            keyboard = json.loads(outputs['keyboard'])
            rows = keyboard['content']['rows']
            self.assertEqual(len(rows), 1)
            buttons = rows[0]['buttons']
            self.assertEqual(len(buttons), 2)
            for button in buttons:
                self.assertRegex(button['id'], r'^[a-z0-9_]+$')
                self.assertLessEqual(len(button['render_data']['label']), 10)
                self.assertEqual(button['render_data']['visited_label'], button['render_data']['label'])
                self.assertEqual(button['action']['type'], 0)
                self.assertEqual(button['action']['permission'], {'type': 2})
            self.assertEqual(
                [b['action']['data'] for b in buttons],
                [
                    f'https://github.com/DevvveQ/WeQ-Remote/releases/download/{tag}/weq-remote-{ver}-android-arm64.apk',
                    f'https://github.com/DevvveQ/WeQ-Remote/releases/download/{tag}/weq-remote-{ver}-ios-arm64-unsigned.ipa',
                ],
            )

    def test_chunked_upload_script_protocol_hashes_retry_and_validation(self):
        script = r'''
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const mod = await import(pathToFileURL(process.env.UPLOAD_SCRIPT).href);
const dir = mkdtempSync(join(tmpdir(), 'weq-qq-upload-'));

try {
  // 1) > 10,002,432 字节时校验 md5_10m 与全量 md5 区分开。
  const bigSize = mod.MD5_10M_SIZE + 17;
  const bigBuf = Buffer.alloc(bigSize, 0x41);
  bigBuf[bigSize - 1] = 0x42;
  const bigPath = join(dir, 'big.zip');
  writeFileSync(bigPath, bigBuf);
  const bigHashes = await mod.computeHashes(bigPath, bigSize);
  assert.equal(bigHashes.md5, createHash('md5').update(bigBuf).digest('hex'));
  assert.equal(bigHashes.sha1, createHash('sha1').update(bigBuf).digest('hex'));
  assert.equal(bigHashes.md5_10m, createHash('md5').update(bigBuf.subarray(0, mod.MD5_10M_SIZE)).digest('hex'));
  assert.notEqual(bigHashes.md5_10m, bigHashes.md5);

  // 2) > 5 MB 文件兼容 0 起始与 1 起始分片索引，遇到 50015014 重试成功，日志和报错均不泄漏敏感值。
  const size = 6 * 1024 * 1024 + 123;
  const payload = Buffer.alloc(size);
  for (let i = 0; i < size; i += 97) payload[i] = i % 251;
  const apkZip = join(dir, 'weq-remote-1.1.2-android-arm64.apk.zip');
  writeFileSync(apkZip, payload);

  const blockSize = 4 * 1024 * 1024;
  const secret = 'SUPER_SECRET_VALUE';
  const groupOpenid = 'GROUP_OPENID_SECRET';
  const token = 'TOKEN_SECRET_VALUE';
  const presigned1 = 'https://cos.example.invalid/part1?sig=TOPSECRET1';
  const presigned2 = 'https://cos.example.invalid/part2?sig=TOPSECRET2';

  const makeRes = (status, obj) => ({
    ok: status >= 200 && status < 300,
    status,
    text: async () => JSON.stringify(obj),
  });

  for (const startIndex of [0, 1]) {
    const calls = [];
    const puts = [];
    const logs = [];
    const sleeps = [];
    let putFirstCalls = 0;
    let finishFirstCalls = 0;

    const fetchImpl = async (url, init) => {
      const body = JSON.parse(init.body);
      calls.push({ url, body });
      if (url === mod.TOKEN_URL) {
        return makeRes(200, { access_token: token });
      }
      if (url.endsWith('/upload_prepare')) {
        return makeRes(200, {
          upload_id: `up_${startIndex}`,
          block_size: startIndex === 0 ? String(blockSize) : blockSize,
          parts: [
            { index: startIndex, presigned_url: presigned1 },
            { index: startIndex + 1, presigned_url: presigned2 },
          ],
        });
      }
      if (url.endsWith('/upload_part_finish')) {
        if (body.part_index === startIndex) {
          finishFirstCalls += 1;
          if (finishFirstCalls === 1) {
            return makeRes(500, { code: 50015014, message: `transient ${groupOpenid} ${presigned1}` });
          }
        }
        return makeRes(200, {});
      }
      if (url.endsWith('/files')) {
        assert.equal(body.file_data, undefined, 'must not use base64 file_data');
        assert.equal(body.upload_id, `up_${startIndex}`);
        return makeRes(200, { file_info: `fi_${startIndex}` });
      }
      if (url.endsWith('/messages')) {
        assert.equal(body.msg_type, 7);
        assert.equal(body.media.file_info, `fi_${startIndex}`);
        return makeRes(200, { id: `msg_${startIndex}` });
      }
      throw new Error(`Unexpected URL: ${url}`);
    };

    const results = await mod.uploadAndSendFiles(
      [apkZip],
      { QQ_APPID: 'app_1', QQ_SECRET: secret, QQ_GROUP_OPENID: groupOpenid },
      {
        fetchImpl,
        putChunk: async (url, buf) => {
          if (url === presigned1) {
            putFirstCalls += 1;
            if (putFirstCalls === 1) {
              const err = new Error('COS PUT failed (503)');
              err.status = 503;
              throw err;
            }
          }
          puts.push({ url, buf: Buffer.from(buf) });
        },
        sleep: async (ms) => { sleeps.push(ms); },
        log: (line) => { logs.push(String(line)); },
      },
    );
    assert.equal(results.length, 1);
    assert.equal(results[0].id, `msg_${startIndex}`);
    assert.equal(putFirstCalls, 2);
    assert.equal(finishFirstCalls, 2);
    assert.deepEqual(sleeps, [1500, 1500]);
    assert.equal(puts.length, 2);
    assert.equal(Buffer.concat(puts.map((p) => p.buf)).equals(payload), true);

    const prep = calls.find((c) => c.url.endsWith('/upload_prepare')).body;
    assert.equal(prep.file_type, 4);
    assert.equal(prep.file_name, 'weq-remote-1.1.2-android-arm64.apk.zip');
    assert.equal(prep.file_size, size);
    assert.equal(prep.md5, createHash('md5').update(payload).digest('hex'));
    assert.equal(prep.md5_10m, prep.md5);

    const finish2 = calls.filter((c) => c.url.endsWith('/upload_part_finish')).at(-1).body;
    assert.equal(finish2.part_index, startIndex + 1);
    assert.equal(finish2.block_size, size - blockSize);
    assert.equal(finish2.md5, createHash('md5').update(payload.subarray(blockSize)).digest('hex'));

    const allLogs = logs.join('\n');
    for (const sensitive of [secret, groupOpenid, token, 'TOPSECRET1', 'TOPSECRET2']) {
      assert.equal(allLogs.includes(sensitive), false, `log leaked ${sensitive}`);
    }
  }

  // 3) upload_prepare 直接返回 file_info（秒传）时跳过分片上传。
  const hitCalls = [];
  const hitResults = await mod.uploadAndSendFiles(
    [apkZip],
    { QQ_APPID: 'app_1', QQ_SECRET: secret, QQ_GROUP_OPENID: groupOpenid },
    {
      fetchImpl: async (url, init) => {
        hitCalls.push({ url, body: JSON.parse(init.body) });
        if (url === mod.TOKEN_URL) return makeRes(200, { access_token: token });
        if (url.endsWith('/upload_prepare')) return makeRes(200, { file_info: 'fi_instant' });
        if (url.endsWith('/messages')) return makeRes(200, { id: 'msg_instant' });
        throw new Error(`Unexpected URL: ${url}`);
      },
      putChunk: async () => { throw new Error('must not upload on instant hit'); },
      log: () => {},
    },
  );
  assert.equal(hitResults[0].id, 'msg_instant');
  assert.equal(hitCalls.some((c) => c.url.endsWith('/upload_part_finish')), false);

  // 4) 永久 400 错误不重试，且错误消息不含 groupOpenid。
  let permCalls = 0;
  await assert.rejects(
    () => mod.uploadAndSendFiles(
      [apkZip],
      { QQ_APPID: 'app_1', QQ_SECRET: secret, QQ_GROUP_OPENID: groupOpenid },
      {
        fetchImpl: async (url) => {
          if (url === mod.TOKEN_URL) return makeRes(200, { access_token: token });
          permCalls += 1;
          return makeRes(400, { code: 40034001, message: `bad ${groupOpenid} ${secret}` });
        },
        sleep: async () => { throw new Error('must not sleep'); },
        log: () => {},
      },
    ),
    (err) => {
      assert.equal(err.message.includes('upload_prepare failed (400)'), true);
      assert.equal(err.message.includes(groupOpenid), false);
      assert.equal(err.message.includes(secret), false);
      return true;
    },
  );
  assert.equal(permCalls, 1);

  // 5) 空文件在申请 token 前直接拒绝。
  const emptyPath = join(dir, 'empty.zip');
  writeFileSync(emptyPath, Buffer.alloc(0));
  let tokenCalled = false;
  await assert.rejects(
    () => mod.uploadAndSendFiles(
      [emptyPath],
      { QQ_APPID: 'app_1', QQ_SECRET: secret, QQ_GROUP_OPENID: groupOpenid },
      { fetchImpl: async () => { tokenCalled = true; throw new Error('should not fetch'); } },
    ),
    /empty file/,
  );
  assert.equal(tokenCalled, false);

  // 6) 非 HTTPS 上传地址被拒绝。
  await assert.rejects(
    () => mod.putToCOS('http://cos.example.invalid/part1', Buffer.from('x')),
    /non-HTTPS/,
  );
} finally {
  rmSync(dir, { recursive: true, force: true });
}
'''
        result = subprocess.run(
            ['node', '--input-type=module', '-e', script],
            env=dict(os.environ, UPLOAD_SCRIPT=str(UPLOAD_SCRIPT)),
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr or result.stdout)


if __name__ == '__main__':
    unittest.main()
