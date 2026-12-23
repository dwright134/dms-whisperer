// Run with: node --test tests/whisper-cpp-commands.test.mjs
// Decoding without timestamp tokens makes whisper.cpp lose words every 30 s, so
// neither whisper.cpp backend may turn them off, and the time ranges whisper-cli
// then prints must not reach the delivered text.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const source = readFileSync(new URL('../Whisperer.qml', import.meta.url), 'utf8');

function harness() {
    const delivered = [];
    const context = vm.createContext({
        whisperBin: '/bin/whisper-cli', modelPath: '/model.bin', recordingPath: '/rec.wav',
        serverUrl: 'http://127.0.0.1:8910', language: 'en', transcribeThreads: 4,
        whisperUseGpu: false, translateToEnglish: false, vocabPrompt: '',
        sttState: 'transcribing', noSpeech() { delivered.push(null); },
        matchSnippet: () => null, hasSpeechChars: text => /[a-z0-9]/i.test(text),
        deliver(text) { delivered.push(text); },
    });
    for (const name of ['whisperCppCommand', 'whisperServerCommand', 'handleTranscript']) {
        const match = source.match(new RegExp(`^    function ${name}\\([^]*?^    }`, 'm'));
        assert.ok(match, `missing QML function ${name}`);
        vm.runInContext(match[0], context);
    }
    return { context, delivered };
}

test('whisper-cli keeps timestamp decoding on', () => {
    const command = Array.from(harness().context.whisperCppCommand());
    assert.ok(!command.includes('--no-timestamps') && !command.includes('-nt'));
});

test('whisper-server keeps timestamp decoding on', () => {
    const command = Array.from(harness().context.whisperServerCommand());
    assert.ok(command.includes('no_timestamps=false'));
    assert.ok(command.includes('response_format=text'));
});

test('time ranges printed by whisper-cli are stripped from the transcript', () => {
    const { context, delivered } = harness();
    context.handleTranscript('\n[00:00:00.000 --> 00:00:07.280]   My fellow Americans,\n'
        + '[00:00:07.280 --> 00:00:14.840]   this day has brought terrible news.\n');
    assert.deepEqual(delivered, ['My fellow Americans, this day has brought terrible news.']);
});

test('a transcript with only time ranges counts as no speech', () => {
    const { context, delivered } = harness();
    context.handleTranscript('\n[00:00:00.000 --> 00:00:02.000]   [BLANK_AUDIO]\n');
    assert.deepEqual(delivered, [null]);
});
