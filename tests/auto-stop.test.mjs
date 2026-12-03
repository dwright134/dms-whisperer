// Run with: node --test tests/auto-stop.test.mjs
// Drive handleLevel() with synthetic level-meter peaks (one per 100ms chunk)
// on a fake clock, and check when the silence auto-stop fires.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const source = readFileSync(new URL('../Whisperer.qml', import.meta.url), 'utf8');
const chunkMs = 100;

function harness() {
    let now = 0;
    const context = vm.createContext({
        Date: { now: () => now },
        s16PeakMax: 32768, levelWarmup: 3, levelHistory: new Array(22).fill(0),
        sttState: 'recording', autoStopEnabled: true, autoStopSeconds: 3,
        noiseFloor: 500, voiceHeard: false, lastVoiceAt: 0, stoppedAt: -1,
    });
    context.stopRecording = () => { context.stoppedAt = now; context.sttState = 'stopping'; };
    const match = source.match(/^    function handleLevel\([^]*?^    }/m);
    assert.ok(match, 'missing QML function handleLevel');
    vm.runInContext(match[0], context);
    // Feed `seconds` worth of chunks; peakAt(i) gives the peak of chunk i
    const feed = (seconds, peakAt) => {
        for (let i = 0; i < seconds * 1000 / chunkMs && context.stoppedAt < 0; i++) {
            now += chunkMs;
            context.handleLevel(peakAt(i));
        }
    };
    return { context, feed, now: () => now };
}

// Speech without a pause long enough to drop below the floor: peaks wander
// between ~6000 and ~9000 (roughly -15 to -11 dBFS)
const speech = i => 6000 + (i * 733) % 3000;

test('sustained speech does not trip the auto-stop', () => {
    const { context: c, feed } = harness();
    feed(1, () => 300);
    feed(60, speech);
    assert.equal(c.stoppedAt, -1, 'recording was auto-stopped mid-speech');
    assert.equal(c.voiceHeard, true);
});

test('auto-stop fires once speech is followed by silence', () => {
    const { context: c, feed, now } = harness();
    feed(1, () => 300);
    feed(20, speech);
    const speechEnd = now();
    feed(10, () => 300);
    assert.ok(c.stoppedAt > 0, 'auto-stop never fired');
    assert.equal(c.stoppedAt - speechEnd, c.autoStopSeconds * 1000);
});

test('floor still adapts to steady room noise', () => {
    const { context: c, feed, now } = harness();
    // Noise well above the 250 minimum threshold, but no voice yet
    feed(5, i => 850 + (i * 37) % 100);
    assert.equal(c.voiceHeard, false);
    assert.equal(c.stoppedAt, -1);
    assert.ok(c.noiseFloor >= 850 && c.noiseFloor < 1000, `floor ${c.noiseFloor} did not settle on the noise`);
    feed(20, speech);
    assert.equal(c.stoppedAt, -1, 'recording was auto-stopped mid-speech');
    const speechEnd = now();
    feed(10, i => 850 + (i * 37) % 100);
    assert.equal(c.stoppedAt - speechEnd, c.autoStopSeconds * 1000);
});

test('auto-stop stays off when disabled', () => {
    const { context: c, feed } = harness();
    c.autoStopEnabled = false;
    feed(5, speech);
    feed(10, () => 300);
    assert.equal(c.stoppedAt, -1);
});
