use serde_json::Value;
use std::{collections::VecDeque, ops::Range};
use wasmparser::{Validator, WasmFeatures};
use wasmtime::{
    Caller, Config, Engine, Error, ExternType, Linker, Memory, Module, Result, Store, StoreLimits,
    StoreLimitsBuilder, TypedFunc, ValType, ensure,
};

const MAX_MODULE: usize = 512 * 1024;
const MAX_MESSAGE: usize = 64 * 1024;
const MAX_MEMORY: usize = 8 * 1024 * 1024;
const JOB_FUEL: u64 = 2_000_000;
const ROOM_FUEL: u64 = 500_000;

#[derive(Clone, Copy, PartialEq)]
pub enum Profile {
    Job,
    Room,
    Rules,
}

pub struct Modules {
    engine: Engine,
    cache: VecDeque<(Vec<u8>, Profile, Module)>,
}

impl Modules {
    pub fn new() -> Result<Self> {
        let mut config = Config::new();
        config
            .consume_fuel(true)
            .wasm_memory64(false)
            .wasm_multi_memory(false)
            .wasm_relaxed_simd(false)
            .wasm_simd(false)
            .cranelift_nan_canonicalization(true);
        Ok(Self {
            engine: Engine::new(&config)?,
            cache: VecDeque::new(),
        })
    }

    pub fn get(&mut self, binary: &[u8], profile: Profile) -> Result<(Module, bool)> {
        ensure!(
            binary.starts_with(b"\0asm") && binary.len() <= MAX_MODULE,
            "Invalid worker module"
        );
        if let Some(index) = self
            .cache
            .iter()
            .position(|(bytes, saved, _)| bytes == binary && *saved == profile)
        {
            let entry = self.cache.remove(index).unwrap();
            let module = entry.2.clone();
            self.cache.push_front(entry);
            return Ok((module, false));
        }
        if profile == Profile::Rules {
            let features =
                (WasmFeatures::WASM1 | WasmFeatures::SIGN_EXTENSION | WasmFeatures::BULK_MEMORY)
                    - WasmFeatures::FLOATS;
            Validator::new_with_features(features).validate_all(binary)?;
        }
        let module = Module::from_binary(&self.engine, binary)?;
        for import in module.imports() {
            ensure!(
                profile == Profile::Job && import.module() == "livefire" && import.name() == "call",
                "Unsupported worker import"
            );
            check_function(
                Some(import.ty()),
                &[const { ValType::I32 }; 6],
                &[ValType::I32],
            )?;
        }
        let Some(ExternType::Memory(memory)) = module.get_export("memory") else {
            return Err(Error::msg("Worker must export memory"));
        };
        ensure!(memory.minimum() <= 128, "Worker memory exceeds 8 MiB");
        check_function(module.get_export("alloc"), &[ValType::I32], &[ValType::I32])?;
        check_function(
            module.get_export("invoke"),
            &[ValType::I32, ValType::I32],
            &[ValType::I64],
        )?;
        if self.cache.len() >= 8 {
            self.cache.pop_back();
        }
        self.cache
            .push_front((binary.to_vec(), profile, module.clone()));
        Ok((module, true))
    }
}

fn check_function(
    export: Option<ExternType>,
    params: &[ValType],
    results: &[ValType],
) -> Result<()> {
    let Some(ExternType::Func(function)) = export else {
        return Err(Error::msg("Missing worker ABI function"));
    };
    let types_match = |actual: Vec<ValType>, expected: &[ValType]| {
        actual.len() == expected.len()
            && actual
                .iter()
                .zip(expected)
                .all(|(actual, expected)| ValType::eq(actual, expected))
    };
    ensure!(
        types_match(function.params().collect(), params)
            && types_match(function.results().collect(), results),
        "Incompatible worker ABI"
    );
    Ok(())
}

struct State {
    limits: StoreLimits,
    approved: bool,
    invoking: bool,
    called: bool,
}

pub struct Guest {
    store: Store<State>,
    memory: Memory,
    alloc: TypedFunc<i32, i32>,
    invoke: TypedFunc<(i32, i32), i64>,
}

impl Guest {
    pub fn new(module: &Module, host: bool) -> Result<Self> {
        let engine = module.engine();
        let limits = StoreLimitsBuilder::new()
            .memory_size(MAX_MEMORY)
            .table_elements(4096)
            .instances(1)
            .tables(1)
            .memories(1)
            .build();
        let mut store = Store::new(
            engine,
            State {
                limits,
                approved: host,
                invoking: false,
                called: false,
            },
        );
        store.limiter(|state| &mut state.limits);
        store.set_fuel(JOB_FUEL)?;
        let mut linker = Linker::new(engine);
        linker.func_wrap("livefire", "call", call)?;
        let instance = linker.instantiate(&mut store, module)?;
        let memory = instance
            .get_memory(&mut store, "memory")
            .ok_or_else(|| Error::msg("Missing worker memory"))?;
        let alloc = instance.get_typed_func(&mut store, "alloc")?;
        let invoke = instance.get_typed_func(&mut store, "invoke")?;
        Ok(Self {
            store,
            memory,
            alloc,
            invoke,
        })
    }

    pub fn invoke(&mut self, input: &Value, room: bool) -> Result<Value> {
        if room {
            self.store.set_fuel(ROOM_FUEL)?;
        }
        let data = serde_json::to_vec(input)?;
        ensure!(data.len() <= MAX_MESSAGE, "Worker input exceeds limit");
        let pointer = self.alloc.call(&mut self.store, data.len() as i32)?;
        let range = memory_range(
            pointer.into(),
            data.len() as i64,
            self.memory.data_size(&self.store),
        )?;
        self.memory.write(&mut self.store, range.start, &data)?;
        self.store.data_mut().invoking = true;
        let result = self
            .invoke
            .call(&mut self.store, (pointer, data.len() as i32));
        self.store.data_mut().invoking = false;
        let packed = result?;
        let range = memory_range(
            packed >> 32,
            packed & 0xffff_ffff,
            self.memory.data_size(&self.store),
        )?;
        Ok(serde_json::from_slice(
            &self.memory.data(&self.store)[range],
        )?)
    }
}

fn memory_range(pointer: i64, length: i64, memory_size: usize) -> Result<Range<usize>> {
    ensure!(
        pointer >= 0 && (0..=MAX_MESSAGE as i64).contains(&length),
        "Invalid guest memory range"
    );
    let (start, length) = (pointer as usize, length as usize);
    let end = start
        .checked_add(length)
        .filter(|end| *end <= memory_size)
        .ok_or_else(|| Error::msg("Invalid guest memory range"))?;
    Ok(start..end)
}

fn call(
    mut caller: Caller<'_, State>,
    name: i32,
    name_size: i32,
    arg: i32,
    arg_size: i32,
    out: i32,
    capacity: i32,
) -> Result<i32> {
    let state = caller.data_mut();
    ensure!(
        state.approved && state.invoking && !state.called,
        "Host call is unavailable"
    );
    state.called = true;
    let memory = caller
        .get_export("memory")
        .and_then(|export| export.into_memory())
        .ok_or_else(|| Error::msg("Missing guest memory"))?;
    let data = memory.data(&caller);
    let name =
        std::str::from_utf8(&data[memory_range(name.into(), name_size.into(), data.len())?])?;
    let input =
        serde_json::from_slice(&data[memory_range(arg.into(), arg_size.into(), data.len())?])?;
    let output = memory_range(out.into(), capacity.into(), data.len())?;
    let reply = serde_json::to_vec(&super::host_call(name, input)?)?;
    ensure!(
        reply.len() <= output.len(),
        "Host response exceeds guest buffer"
    );
    memory.write(&mut caller, output.start, &reply)?;
    Ok(reply.len() as i32)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn stores_are_fresh_for_jobs_and_persistent_for_rooms() -> Result<()> {
        let mut engine = Modules::new()?;
        let binary = include_bytes!("../../test/fixtures/counter.wasm");
        let (module, cold) = engine.get(binary, Profile::Room)?;
        assert!(cold);
        assert!(!engine.get(binary, Profile::Room)?.1);
        let mut room = Guest::new(&module, false)?;
        let mut other = Guest::new(&module, false)?;
        assert_eq!(room.invoke(&json!({}), true)?, json!(1));
        assert_eq!(room.invoke(&json!({}), true)?, json!(2));
        assert_eq!(other.invoke(&json!({}), true)?, json!(1));
        Ok(())
    }

    #[test]
    fn profiles_enforce_imports_memory_and_fuel() -> Result<()> {
        let mut engine = Modules::new()?;
        let host_call = include_bytes!("../../test/fixtures/host-call.wasm");
        assert!(engine.get(host_call, Profile::Job).is_ok());
        assert!(engine.get(host_call, Profile::Room).is_err());
        assert!(engine.get(host_call, Profile::Rules).is_err());
        assert!(
            engine
                .get(
                    include_bytes!("../../test/fixtures/float-result.wasm"),
                    Profile::Rules
                )
                .is_err()
        );

        let job = |memory, body| {
            wat::parse_str(format!(
                "(module (memory (export \"memory\") {memory})
             (func (export \"alloc\") (param i32) (result i32) i32.const 0)
             (func (export \"invoke\") (param i32 i32) (result i64) {body}))"
            ))
        };
        assert!(engine.get(&job(129, "i64.const 0")?, Profile::Job).is_err());
        let (looping, _) = engine.get(&job(1, "(loop br 0) i64.const 0")?, Profile::Job)?;
        assert!(
            Guest::new(&looping, false)?
                .invoke(&json!({}), false)
                .is_err()
        );
        Ok(())
    }
}
