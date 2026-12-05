use std::io::{self, Read};
use wasmparser::{Validator, WasmFeatures};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut bytes = Vec::new();
    io::stdin().take(524289).read_to_end(&mut bytes)?;
    if bytes.len() > 524288 {
        return Err("rules module exceeds 512 KiB".into());
    }
    let features = (WasmFeatures::WASM1 | WasmFeatures::SIGN_EXTENSION | WasmFeatures::BULK_MEMORY) - WasmFeatures::FLOATS;
    Validator::new_with_features(features).validate_all(&bytes)?;
    Ok(())
}
