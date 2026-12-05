"""Bounded Wasm ABI. The only guest import is a named host operation."""

from functools import lru_cache
import json

import wasmtime as wasm

MAX_MESSAGE = 64 * 1024


def encode(value):
    return json.dumps(
        value, ensure_ascii=False, allow_nan=False, separators=(",", ":")
    ).encode()


def read_memory(memory, store, pointer, size):
    if (
        pointer < 0
        or size < 0
        or size > MAX_MESSAGE
        or pointer + size > memory.data_len(store)
    ):
        raise ValueError("Invalid guest memory range")
    return bytes(memory.read(store, pointer, pointer + size))


@lru_cache(maxsize=1)
def engine():
    config = wasm.Config()
    config.consume_fuel = True
    config.wasm_threads = False
    config.wasm_memory64 = False
    config.wasm_multi_memory = False
    config.wasm_component_model = False
    config.wasm_relaxed_simd = False
    config.wasm_simd = False
    config.cranelift_nan_canonicalization = True
    return wasm.Engine(config)


@lru_cache(maxsize=8)
def compiled(module_bytes):
    if not module_bytes.startswith(b"\0asm") or len(module_bytes) > 512 * 1024:
        raise ValueError("Invalid Wasm")
    module = wasm.Module(engine(), module_bytes)
    for item in module.imports:
        if item.module != "livefire" or item.name != "call":
            raise ValueError("Unsupported Wasm import")
        signature(item.type, ["i32"] * 6, ["i32"])
    exports = {item.name: item.type for item in module.exports}
    if (
        not isinstance(exports.get("memory"), wasm.MemoryType)
        or exports["memory"].limits.min > 128
    ):
        raise ValueError("Export memory within 8 MiB")
    signature(exports.get("alloc"), ["i32"], ["i32"])
    signature(exports.get("invoke"), ["i32", "i32"], ["i64"])
    return module


def signature(value, params, results):
    if (
        not isinstance(value, wasm.FuncType)
        or list(map(str, value.params)) != params
        or list(map(str, value.results)) != results
    ):
        raise ValueError("Incompatible Wasm ABI signature")


def configure_store(store):
    store.set_limits(
        memory_size=8 * 1024 * 1024,
        table_elements=4096,
        instances=1,
        tables=1,
        memories=1,
    )
    store.set_fuel(2_000_000)


def invoke_guest(store, exports, message, before_invoke=None):
    memory, alloc, invoke = (exports[name] for name in ("memory", "alloc", "invoke"))
    data = encode(message)
    if len(data) > MAX_MESSAGE:
        raise ValueError("Worker input exceeds limit")
    pointer = alloc(store, len(data))
    if pointer < 0 or pointer + len(data) > memory.data_len(store):
        raise ValueError("Invalid input allocation")
    memory.write(store, data, pointer)
    if before_invoke:
        before_invoke()
    packed = invoke(store, pointer, len(data))
    return json.loads(read_memory(memory, store, packed >> 32, packed & 0xFFFFFFFF))


def run(module_bytes, operation, actor, payload, call_provider, context=None):
    module = compiled(bytes(module_bytes))
    with wasm.Store(engine()) as store, wasm.Linker(engine()) as linker:
        configure_store(store)
        int32 = wasm.ValType.i32()
        invoking = False
        called = False

        def provider(caller, name_ptr, name_size, arg_ptr, arg_size, out_ptr, capacity):
            nonlocal called
            if not invoking:
                raise ValueError("Provider calls require an active operation")
            if called:
                raise ValueError("Only one provider call is allowed per invocation")
            called = True
            memory = caller.get("memory")
            if not isinstance(memory, wasm.Memory):
                raise ValueError("Missing guest memory")
            name = read_memory(memory, caller, name_ptr, name_size).decode()
            argument = json.loads(read_memory(memory, caller, arg_ptr, arg_size))
            if (
                out_ptr < 0
                or capacity < 0
                or capacity > MAX_MESSAGE
                or out_ptr + capacity > memory.data_len(caller)
            ):
                raise ValueError("Invalid provider output buffer")
            result = encode(call_provider(name, argument))
            if len(result) > capacity:
                raise ValueError("Provider result exceeds guest buffer")
            memory.write(caller, result, out_ptr)
            return len(result)

        linker.define_func(
            "livefire",
            "call",
            wasm.FuncType([int32] * 6, [int32]),
            provider,
            access_caller=True,
        )

        def begin_invoke():
            nonlocal invoking
            invoking = True

        exports = linker.instantiate(store, module).exports(store)
        return invoke_guest(
            store,
            exports,
            {
                "operation": operation,
                "actor": actor,
                "input": payload,
                **(context or {}),
            },
            begin_invoke,
        )
