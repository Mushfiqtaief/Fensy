use flate2::read::GzDecoder;
use ruzstd::StreamingDecoder;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::Path;

const SQLITE_MAGIC: &[u8; 16] = b"SQLite format 3\0";
const GZIP_MAGIC: [u8; 2] = [0x1F, 0x8B];
const ZSTD_MAGIC: [u8; 4] = [0x28, 0xB5, 0x2F, 0xFD];

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnpackResult {
    pub sha256_compressed: String,
    pub size_bytes: u64,
}

fn hash_and_sniff(file: &mut File) -> Result<(String, [u8; 4], usize), String> {
    file.seek(SeekFrom::Start(0))
        .map_err(|e| format!("Seek start failed: {e}"))?;
    let mut hasher = Sha256::new();
    let mut magic = [0u8; 4];
    let mut magic_filled = 0usize;
    let mut buf = [0u8; 64 * 1024];

    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| format!("Failed reading input database: {e}"))?;
        if n == 0 {
            break;
        }
        if magic_filled < 4 {
            let take = (4 - magic_filled).min(n);
            magic[magic_filled..magic_filled + take].copy_from_slice(&buf[..take]);
            magic_filled += take;
        }
        hasher.update(&buf[..n]);
    }

    file.seek(SeekFrom::Start(0))
        .map_err(|e| format!("Seek reset failed: {e}"))?;

    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{byte:02x}");
    }
    Ok((hex, magic, magic_filled))
}

fn read_up_to_16(reader: &mut dyn Read) -> Result<([u8; 16], usize), String> {
    let mut header = [0u8; 16];
    let mut total = 0usize;
    while total < 16 {
        let n = reader
            .read(&mut header[total..])
            .map_err(|e| format!("Decompression read failed: {e}"))?;
        if n == 0 {
            break;
        }
        total += n;
    }
    Ok((header, total))
}

pub fn unpack_database(input_path: &str, output_path: &str) -> Result<UnpackResult, String> {
    if input_path.trim().is_empty() || output_path.trim().is_empty() {
        return Err("input_path and output_path must not be empty".to_owned());
    }

    let mut input_file =
        File::open(input_path).map_err(|e| format!("Failed to open '{input_path}': {e}"))?;
    let (sha256_compressed, magic, magic_len) = hash_and_sniff(&mut input_file)?;

    let buf_reader = BufReader::new(input_file);
    let mut decoder: Box<dyn Read> = if magic_len >= 4 && magic == ZSTD_MAGIC {
        let zstd = StreamingDecoder::new(buf_reader)
            .map_err(|e| format!("Failed to initialize Zstd decoder: {e}"))?;
        Box::new(zstd)
    } else if magic_len >= 2 && magic[..2] == GZIP_MAGIC {
        Box::new(GzDecoder::new(buf_reader))
    } else {
        Box::new(buf_reader)
    };

    let (header, header_len) = read_up_to_16(&mut *decoder)?;
    if header_len < 16 || &header != SQLITE_MAGIC {
        return Err(
            "Invalid SQLite database payload: missing 'SQLite format 3\\0' magic header".to_owned(),
        );
    }

    if let Some(parent) = Path::new(output_path).parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("Failed to create output directory: {e}"))?;
        }
    }

    let tmp_path = format!("{output_path}.tmp");
    let write_res = (|| -> Result<u64, String> {
        let tmp_file = File::create(&tmp_path)
            .map_err(|e| format!("Failed to create temp file '{tmp_path}': {e}"))?;
        let mut writer = BufWriter::new(tmp_file);
        writer
            .write_all(&header)
            .map_err(|e| format!("Failed writing SQLite header: {e}"))?;
        let rest = std::io::copy(&mut *decoder, &mut writer)
            .map_err(|e| format!("Failed streaming decompressed payload: {e}"))?;
        writer
            .flush()
            .map_err(|e| format!("Failed flushing temp database: {e}"))?;
        Ok(16 + rest)
    })();

    let size_bytes = match write_res {
        Ok(sz) => sz,
        Err(err) => {
            let _ = fs::remove_file(&tmp_path);
            return Err(err);
        }
    };

    if fs::rename(&tmp_path, output_path).is_err() {
        fs::copy(&tmp_path, output_path).map_err(|e| {
            let _ = fs::remove_file(&tmp_path);
            format!("Failed to move temp file to '{output_path}': {e}")
        })?;
        let _ = fs::remove_file(&tmp_path);
    }

    Ok(UnpackResult {
        sha256_compressed,
        size_bytes,
    })
}
