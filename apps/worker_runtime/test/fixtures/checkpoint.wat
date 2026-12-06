(module (memory (export "memory") 1)
      (data (i32.const 0) "\7b\22\24\6c\69\76\65\66\69\72\65\22\3a\22\63\68\65\63\6b\70\6f\69\6e\74\22\2c\22\73\74\61\74\65\22\3a\22\53\41\56\45\44\5f\4d\41\52\4b\45\52\22\7d") (data (i32.const 256) "\7b\22\64\6f\6e\65\22\3a\74\72\75\65\7d")
      (func (export "alloc") (param i32) (result i32) i32.const 4096)
      (func (export "invoke") (param $p i32) (param $n i32) (result i64)
        (block $end (loop $loop
          local.get $n i32.eqz br_if $end
          local.get $p i32.load8_u i32.const 83 i32.eq
          if i64.const 1099511627789 return end
          local.get $p i32.const 1 i32.add local.set $p
          local.get $n i32.const 1 i32.sub local.set $n br $loop))
        i64.const 49))
