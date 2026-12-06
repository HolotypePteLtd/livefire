mod guest;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use guest::{Guest, Modules, Profile};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::{self, BufRead, Read, Write},
};
use wasmtime::{Result, bail, ensure};

const MAX_FRAME: u64 = 800_000;
const MAX_ROOMS: usize = 8;

fn main() -> Result<()> {
    let mut modules = Modules::new()?;
    let mut rooms = HashMap::new();
    while let Some(message) = read_message()? {
        let reply = match dispatch(&mut modules, &mut rooms, &message) {
            Ok(value) => json!({"type": "result", "value": value}),
            Err(error) => json!({"type": "error", "message": error.to_string()}),
        };
        send(&reply)?;
    }
    Ok(())
}

fn dispatch(
    modules: &mut Modules,
    rooms: &mut HashMap<u64, Guest>,
    message: &Value,
) -> Result<Value> {
    let room_id = || {
        message["room"]
            .as_u64()
            .ok_or_else(|| wasmtime::Error::msg("Missing room ID"))
    };
    match message["type"].as_str() {
        Some("validate") => {
            let bytes = module_bytes(message)?;
            let profile = match message["profile"].as_str() {
                Some("room") => Profile::Room,
                Some("rules") => Profile::Rules,
                Some("job") => Profile::Job,
                _ => bail!("Unknown module profile"),
            };
            modules.get(&bytes, profile)?;
            Ok(Value::Null)
        }
        Some("run") => {
            let profile = if message["rules"].as_bool() == Some(true) {
                Profile::Rules
            } else {
                Profile::Job
            };
            let (module, cold) = modules.get(&module_bytes(message)?, profile)?;
            let allow_call = profile == Profile::Job && message["host"].as_bool() == Some(true);
            let mut guest = Guest::new(&module, allow_call)?;
            let value = guest.invoke(&message["input"], false)?;
            Ok(json!({"result": value, "cold": cold}))
        }
        Some("open-room") => {
            let room = room_id()?;
            ensure!(
                rooms.len() < MAX_ROOMS && !rooms.contains_key(&room),
                "Room limit reached"
            );
            let (module, _) = modules.get(&module_bytes(message)?, Profile::Room)?;
            rooms.insert(room, Guest::new(&module, false)?);
            Ok(Value::Null)
        }
        Some("room-event") => {
            let id = room_id()?;
            let Some(guest) = rooms.get_mut(&id) else {
                bail!("Unknown room");
            };
            guest.invoke(&message["input"], true)
        }
        Some("close-room") => {
            rooms.remove(&room_id()?);
            Ok(Value::Null)
        }
        _ => bail!("Unknown host command"),
    }
}

fn module_bytes(message: &Value) -> Result<Vec<u8>> {
    let text = message["module"]
        .as_str()
        .ok_or_else(|| wasmtime::Error::msg("Missing worker module"))?;
    Ok(STANDARD.decode(text)?)
}

fn read_message() -> Result<Option<Value>> {
    let mut frame = Vec::new();
    let length = io::stdin()
        .lock()
        .take(MAX_FRAME + 1)
        .read_until(b'\n', &mut frame)?;
    if length == 0 {
        return Ok(None);
    }
    ensure!(
        frame.last() == Some(&b'\n') && length <= MAX_FRAME as usize,
        "Invalid host frame"
    );
    Ok(Some(serde_json::from_slice(&frame)?))
}

fn send(message: &Value) -> Result<()> {
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, message)?;
    output.write_all(b"\n")?;
    output.flush()?;
    Ok(())
}

fn host_call(name: &str, input: Value) -> Result<Value> {
    send(&json!({"type": "host-call", "name": name, "input": input}))?;
    let reply = read_message()?.ok_or_else(|| wasmtime::Error::msg("Host disconnected"))?;
    ensure!(reply["type"] == "host-result", "Invalid host response");
    ensure!(reply["accepted"] == true, "Host operation failed");
    Ok(reply["value"].clone())
}
