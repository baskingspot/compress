//! Command lz4-flex-oracle is the raw-block and frame interop oracle behind
//! `just lz4-oracle`, the third reference implementation beside pierrec/lz4
//! (Go) and liblz4 (C). It uses lz4_flex's `block::compress_into`,
//! `block::decompress_into`, `frame::FrameEncoder`, and `frame::FrameDecoder`,
//! the consumer's interop target.
//!
//! Usage:
//!
//!   lz4-flex-oracle encode <input-file> <output-file>
//!   lz4-flex-oracle decode <block-file> <expected-file>
//!   lz4-flex-oracle encode-frame <input-file> <output-file>
//!   lz4-flex-oracle decode-frame <frame-file> <expected-file>
//!   lz4-flex-oracle verdicts <records-file>
//!
//! `decode` holds the block to this repository's decoder contract: the decoded
//! bytes must be exactly the expected file, and a longer or shorter decode is
//! a refusal. `decompress_into` treats its output buffer as a maximum, so
//! `verdicts` applies the same contract per record: a record is accepted only
//! when the decode fills `decoded_len` exactly.
//!
//! A records file is a sequence of `u32-le decoded_len`, `u32-le block_len`,
//! and `block_len` bytes, to the end of the file. `verdicts` prints one line
//! per record, `1` for accepted and `0` for refused, so a driver can compare
//! two decoders' verdicts on the same blocks.
//!
//! Exit 0 on success, 1 on a mismatch or codec error, 2 on a usage error.

use std::fs;
use std::io::{Read, Write};
use std::process::ExitCode;

use lz4_flex::block::{compress_into, decompress_into, get_maximum_output_size};
use lz4_flex::frame::{FrameDecoder, FrameEncoder};

/// The largest decoded length or block a record may declare, so a hostile
/// records file cannot ask for an unbounded allocation.
const RECORD_MAX: usize = 1 << 26;

fn fail(message: String) -> ExitCode {
    eprintln!("lz4-flex-oracle: {message}");
    ExitCode::FAILURE
}

fn usage() -> ExitCode {
    eprintln!("usage: lz4-flex-oracle encode <input-file> <output-file>");
    eprintln!("       lz4-flex-oracle decode <block-file> <expected-file>");
    eprintln!("       lz4-flex-oracle encode-frame <input-file> <output-file>");
    eprintln!("       lz4-flex-oracle decode-frame <frame-file> <expected-file>");
    eprintln!("       lz4-flex-oracle verdicts <records-file>");
    ExitCode::from(2)
}

/// `encode`: compress `source` into a `get_maximum_output_size` target, the
/// buffer size `compress_into` requires, and write the block.
fn encode(source: &[u8], out_path: &str) -> ExitCode {
    let mut target = vec![0u8; get_maximum_output_size(source.len())];
    let written = match compress_into(source, &mut target) {
        Ok(written) => written,
        Err(error) => return fail(format!("encode: {error:?}")),
    };
    match fs::write(out_path, &target[..written]) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => fail(format!("write output: {error}")),
    }
}

/// `decode`: decompress into an exact-capacity target and compare the bytes.
fn decode(block: &[u8], expected: &[u8]) -> ExitCode {
    let mut target = vec![0u8; expected.len()];
    let written = match decompress_into(block, &mut target) {
        Ok(written) => written,
        Err(error) => return fail(format!("decode: {error}")),
    };
    if written != expected.len() || target != expected {
        return fail(format!(
            "decoded bytes differ ({} vs {})",
            written,
            expected.len()
        ));
    }
    ExitCode::SUCCESS
}

/// `encode-frame`: write `source` through `FrameEncoder` into the output path.
fn encode_frame(source: &[u8], out_path: &str) -> ExitCode {
    let mut encoder = FrameEncoder::new(Vec::new());
    if let Err(error) = encoder.write_all(source) {
        return fail(format!("encode-frame: {error}"));
    }
    let encoded = match encoder.finish() {
        Ok(encoded) => encoded,
        Err(error) => return fail(format!("encode-frame finish: {error}")),
    };
    match fs::write(out_path, &encoded) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => fail(format!("write output: {error}")),
    }
}

/// `decode-frame`: decode the frame and compare the decoded bytes.
fn decode_frame(frame: &[u8], expected: &[u8]) -> ExitCode {
    let mut decoder = FrameDecoder::new(frame);
    let mut decoded = Vec::new();
    if let Err(error) = decoder.read_to_end(&mut decoded) {
        return fail(format!("decode-frame: {error}"));
    }
    if decoded != expected {
        return fail(format!(
            "decoded bytes differ ({} vs {})",
            decoded.len(),
            expected.len()
        ));
    }
    ExitCode::SUCCESS
}

/// One record of a records file.
struct Record<'a> {
    decoded_len: usize,
    block: &'a [u8],
}

/// Parse a records file. `None` means a truncated or oversized record.
fn records(bytes: &[u8]) -> Option<Vec<Record<'_>>> {
    let mut records = Vec::new();
    let mut pos = 0usize;
    while pos < bytes.len() {
        if bytes.len() - pos < 8 {
            return None;
        }
        let decoded_len = u32::from_le_bytes(bytes[pos..pos + 4].try_into().unwrap()) as usize;
        let block_len = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().unwrap()) as usize;
        pos += 8;
        if decoded_len > RECORD_MAX || block_len > RECORD_MAX || bytes.len() - pos < block_len {
            return None;
        }
        records.push(Record {
            decoded_len,
            block: &bytes[pos..pos + block_len],
        });
        pos += block_len;
    }
    Some(records)
}

/// `verdicts`: one accept/refuse line per record, under the exact-length
/// contract this repository's decoder makes.
fn verdicts(bytes: &[u8]) -> ExitCode {
    let Some(records) = records(bytes) else {
        return fail("verdicts: malformed records file".to_string());
    };
    let mut out = String::with_capacity(records.len() * 2);
    for record in &records {
        let mut target = vec![0u8; record.decoded_len];
        let accepted = match decompress_into(record.block, &mut target) {
            Ok(written) => written == record.decoded_len,
            Err(_) => false,
        };
        out.push(if accepted { '1' } else { '0' });
        out.push('\n');
    }
    let mut stdout = std::io::BufWriter::new(std::io::stdout().lock());
    match stdout
        .write_all(out.as_bytes())
        .and_then(|()| stdout.flush())
    {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => fail(format!("write verdicts: {error}")),
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    let command = args.get(1).map(String::as_str).unwrap_or("");
    match (command, args.len()) {
        ("encode", 4) => match fs::read(&args[2]) {
            Ok(source) => encode(&source, &args[3]),
            Err(error) => fail(format!("read input: {error}")),
        },
        ("decode", 4) => {
            let block = match fs::read(&args[2]) {
                Ok(block) => block,
                Err(error) => return fail(format!("read block: {error}")),
            };
            match fs::read(&args[3]) {
                Ok(expected) => decode(&block, &expected),
                Err(error) => fail(format!("read expected: {error}")),
            }
        }
        ("encode-frame", 4) => match fs::read(&args[2]) {
            Ok(source) => encode_frame(&source, &args[3]),
            Err(error) => fail(format!("read input: {error}")),
        },
        ("decode-frame", 4) => {
            let frame = match fs::read(&args[2]) {
                Ok(frame) => frame,
                Err(error) => return fail(format!("read frame: {error}")),
            };
            match fs::read(&args[3]) {
                Ok(expected) => decode_frame(&frame, &expected),
                Err(error) => fail(format!("read expected: {error}")),
            }
        }
        ("verdicts", 3) => match fs::read(&args[2]) {
            Ok(bytes) => verdicts(&bytes),
            Err(error) => fail(format!("read records: {error}")),
        },
        _ => usage(),
    }
}
