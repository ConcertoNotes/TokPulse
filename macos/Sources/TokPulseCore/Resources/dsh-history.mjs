import { openSync, closeSync, fstatSync, readFileSync } from 'node:fs';
import { StringDecoder } from 'node:string_decoder';
import { zstdDecompressSync } from 'node:zlib';

const limit = 8 * 1024 * 1024;
const wanted = ['session', 'session/end-seed', 'request/context', 'request/header', 'model/selection', 'assistant/message'];
const markers = wanted.map(type => JSON.stringify(type));
let outputBytes = 0;

function project(line) {
    if (line.length > limit || !markers.some(marker => line.includes(marker))) return;
    let entry;
    try { entry = JSON.parse(line); } catch { return; }
    if (!entry || !wanted.includes(entry.type)) return;
    const { type, id, isSeeded, seq, time, data } = entry;
    const u = data?.usage;
    const usage = u && {
        inputTokens: u.inputTokens, outputTokens: u.outputTokens,
        cacheReadTokens: u.cacheReadTokens, cacheWriteTokens: u.cacheWriteTokens
    };
    const row = JSON.stringify({ type, id, isSeeded, seq, time,
        data: { model: data?.model ?? data?.header?.config?.model, usage } }) + '\n';
    outputBytes += Buffer.byteLength(row);
    if (outputBytes > 16 * 1024 * 1024) throw new Error('Usage projection is too large');
    process.stdout.write(row);
}

// DSH appends independent Zstandard frames. Split the framing here and let
// Node's Zstandard decoder handle each frame's actual compression.
function frameEnd(buffer, start) {
    let offset = start + 4;
    if (offset >= buffer.length) return null;
    const flag = buffer[offset++];
    const single = (flag & 0x20) !== 0;
    const length = [single ? 1 : 0, 2, 4, 8][flag >> 6];
    offset += (single ? 0 : 1) + [0, 1, 2, 4][flag & 3] + length;
    while (offset + 3 <= buffer.length) {
        const header = buffer.readUIntLE(offset, 3);
        const type = (header >> 1) & 3;
        if (type === 3) throw new Error('Unsupported Zstandard block');
        offset += 3 + (type === 1 ? 1 : header >> 3);
        if (offset > buffer.length) return null;
        if (header & 1) {
            const end = offset + ((flag & 4) ? 4 : 0);
            return end <= buffer.length ? end : null;
        }
    }
    return null;
}

const file = openSync(process.argv[2] ?? process.argv[1], 'r');
let source;
try {
    if (fstatSync(file).size > 128 * 1024 * 1024) throw new Error('Archive is too large');
    source = readFileSync(file);
} finally {
    closeSync(file);
}

const decoder = new StringDecoder('utf8');
let carry = '';
let discard = false;
for (let start = 0; start + 4 <= source.length;) {
    const magic = source.readUInt32LE(start);
    if (magic >= 0x184D2A50 && magic <= 0x184D2A5F) {
        if (start + 8 > source.length) break;
        start += 8 + source.readUInt32LE(start + 4);
        continue;
    }
    if (magic !== 0xFD2FB528) throw new Error('Unknown Zstandard frame');
    const end = frameEnd(source, start);
    if (end === null) break; // The client may still be writing its final frame.
    const frame = zstdDecompressSync(source.subarray(start, end), { maxOutputLength: 64 * 1024 * 1024 });
    start = end;
    for (const fragment of decoder.write(frame).match(/[^\n]*\n|[^\n]+$/g) ?? []) {
        if (fragment.endsWith('\n')) {
            if (!discard) project(carry + fragment.slice(0, -1));
            discard = false;
            carry = '';
        } else if (!discard) {
            carry += fragment;
            if (carry.length > limit) {
                discard = true;
                carry = '';
            }
        }
    }
}
