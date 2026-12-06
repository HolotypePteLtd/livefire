(module (memory (export "memory") 1)
  (func (export "alloc") (param i32) (result i32) i32.const 0)
  (func (export "invoke") (param i32 i32) (result i64) local.get 1 i64.extend_i32_u))
