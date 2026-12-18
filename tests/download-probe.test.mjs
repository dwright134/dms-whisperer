// Run with: node --test tests/download-probe.test.mjs
// Verify that progress polling and cancel cleanup for both whisper.cpp and
// faster-whisper never self-match their own `sh -c` argv with pgrep/pkill.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import vm from 'node:vm';

const source = readFileSync(new URL('../WhispererSettings.qml', import.meta.url), 'utf8');

function extractFn(name) {
    const re = new RegExp(`^    function ${name}\\([^]*?^    }`, 'm');
    const match = source.match(re);
    assert.ok(match, `missing QML function ${name}`);
    return match[0];
}

function makeHarness(tmpDir) {
    const commands = [];
    const context = vm.createContext({
        modelsDir: join(tmpDir, 'models'),
        fwDir: join(tmpDir, 'faster-whisper'),
        cancelling: {},
        fwCancelling: {},
        downloadPercent: { 'medium.en': 50 },
        fwDownloadPercent: { 'medium.en': 50 },
        Proc: {
            runCommand: (_id, argv, cb) => {
                commands.push({ argv, cb });
            },
        },
        refresh: () => {},
        fwRefresh: () => {},
    });
    for (const fn of ['modelFile', 'modelFullPath', 'downloadProbe', 'cancelDownload', 'formatDownloadError', 'fwModelDir', 'fwProbe', 'fwCancel']) {
        vm.runInContext(extractFn(fn), context);
    }
    return { context, commands };
}

test('whisper.cpp progress probe does not self-match its own shell', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-probe-'));
    try {
        const { context } = makeHarness(tmpDir);
        mkdirSync(context.modelsDir, { recursive: true });
        const basePath = context.modelFullPath('medium.en');
        const partPath = basePath + '.part';
        writeFileSync(partPath, '1234567890');

        const probe = context.downloadProbe('medium.en');
        const out = execFileSync('sh', [
            '-c',
            'stat -c %s "$1.part" 2>/dev/null || echo 0; pgrep -fc "$2" 2>/dev/null || echo 0',
            '_',
            basePath,
            probe,
        ], { encoding: 'utf8' });

        const [size, alive] = out.trim().split('\n').map(Number);
        assert.equal(size, 10);
        assert.equal(alive, 0, 'pgrep -fc self-matched the polling shell');
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('whisper.cpp cancelDownload removes .part without killing its own shell', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-cancel-'));
    try {
        const { context, commands } = makeHarness(tmpDir);
        mkdirSync(context.modelsDir, { recursive: true });
        const partPath = context.modelFullPath('medium.en') + '.part';
        writeFileSync(partPath, 'partial');

        context.cancelDownload({ name: 'medium.en' });
        assert.equal(commands.length, 1);
        const [bin, ...args] = commands[0].argv;
        execFileSync(bin, args);

        assert.equal(existsSync(partPath), false, '.part file should be deleted by cancelDownload');
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('faster-whisper progress probe does not self-match its own shell', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-fw-probe-'));
    try {
        const { context } = makeHarness(tmpDir);
        const modelDir = context.fwModelDir('medium.en');
        const partDir = modelDir + '.part';
        mkdirSync(partDir, { recursive: true });
        writeFileSync(join(partDir, 'model.bin'), 'abcdef');

        const probe = context.fwProbe('medium.en');
        const out = execFileSync('sh', [
            '-c',
            'stat -c %s "$1.part/model.bin" 2>/dev/null || echo 0; pgrep -fc "$2" 2>/dev/null || echo 0',
            '_',
            modelDir,
            probe,
        ], { encoding: 'utf8' });

        const [size, alive] = out.trim().split('\n').map(Number);
        assert.equal(size, 6);
        assert.equal(alive, 0, 'pgrep -fc self-matched the faster-whisper polling shell');
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('faster-whisper fwCancel removes .part dir without killing its own shell', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-fw-cancel-'));
    try {
        const { context, commands } = makeHarness(tmpDir);
        const partDir = context.fwModelDir('medium.en') + '.part';
        mkdirSync(partDir, { recursive: true });
        writeFileSync(join(partDir, 'model.bin'), 'partial');

        context.fwCancel({ name: 'medium.en' });
        assert.equal(commands.length, 1);
        const [bin, ...args] = commands[0].argv;
        execFileSync(bin, args);

        assert.equal(existsSync(partDir), false, '.part directory should be deleted by fwCancel');
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('formatDownloadError surfaces actual vs expected bytes on size mismatch', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-errmsg-'));
    try {
        const { context } = makeHarness(tmpDir);
        const msg = context.formatDownloadError('medium.en', 3, 'size-mismatch:1533774781:1528008539\n');
        assert.match(msg, /1533774781 bytes/);
        assert.match(msg, /expected 1528008539 bytes/);
        assert.match(msg, /upstream model file may have changed/);
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});
