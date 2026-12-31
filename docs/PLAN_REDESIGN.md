# Plan de Rediseño de `z-interpreter` (Base: v0.4.51)

Objetivos obligatorios:
1. **Bytecode VM como único motor de ejecución** (100% ECMA-262, eliminación total del AST Tree-Walker).
2. **Compilación modular en objetos `.o` independientes (Zig 0.17)** sin recompilación en cascada ni fugas de caché.
3. **Ecosistema de plugins nativos "al metal"** (`.a` estáticos y `.so` dinámicos sin duplicar el motor ni sacrificar memoria/GC).

---

## 1. Arquitectura de unidades `.o` y 4 módulos ABI separados

Ningún `.o` importa archivos ni structs internos de otro `.o`. La frontera se define mediante **4 módulos ABI independientes** (sin `src/abi/root.zig` compartido para evitar invalidaciones cruzadas de caché):

- **`abi_value` (`src/abi/value_abi.zig`)**: `JsBits = u64`, constantes NaN-box (`CANONICAL_NAN`, `BASE_TAG`, `TAG_UNDEFINED`, `TAG_NULL`, `TAG_TRUE`, `TAG_FALSE`, `PTR_MASK`), decodificación inline de primitivos/tags y `extern struct ZIntAlloc` (`ctx`, `alloc(ctx, len, log2_align)`, `free(ctx, ptr, len, log2_align)` `callconv(.c)`, espejando `std.mem.Allocator.VTable` para preservar tamaño y alineación exactos con `std.testing.allocator` o `smp_allocator` entre `.o`). No importa `zvalue`. *(El espejo C `include/zint_abi.h` es opcional en Fase 1C, solo para plugins C/C++/Rust de `z-run`.)*
- **`abi_rt` (`src/abi/rt_abi.zig`)**: handles opacos (`RtHandle`, `EnvHandle`, `RealmHandle`, `ChunkHandle`, `FuncHandle`, `ClosureHandle`, `RootHandle`, `TemplateHandle`), `extern struct CallResult { val: JsBits, err_code: u32 }`, `NativeFastFlags`, `BufferView`, vtable versionada `extern struct ZIntHostApi` (`abi_version`, `struct_size`) y declaraciones `extern fn zrt_*`.
- **`abi_ir` (`src/abi/ir_abi.zig`)**: `Opcode = enum(u8)` completo (`0..127` banda JIT — `0..64` activos, `65..127` reservados — y `128..255` alto nivel), `extern struct Op`, `CompiledChunk`, `BytecodeFunc`, `ConstantDesc`, `ExceptionRange`, `UpvalueDesc`, `ClassBlueprint`, `ModuleMeta`. Sin punteros `*zparser.Node` ni `*zfunctions.FunctionNode`.
- **`abi_jit` (`src/abi/jit_abi.zig`)**: `extern struct JitOp { opcode: u8, a: u8, b: u8, c: u8 }`, constantes `OP_*: u8` **solo para `0..127` (`0..64` activos)**, `JitLayoutTable`, `JitHelperTable`, `JitRuntimeContext`, `OsrContext`, `PropIC` y declaraciones `extern fn zjit_*`.

### Matriz estricta de unidades `.o` e imports ABI

| Unidad (`.o`) | Responsabilidades | Módulos ABI | Crates hoja permitidos | Superficie ABI exportada (`callconv(.c)`) | ¿Recompila al añadir opcodes `128..255`? |
|---|---|---|---|---|---|
| **`ast_compiler.o`** | `zparser`, `zstatements`, `zfunctions`, ASI/strict (`interpreter_class.zig::parseProgramWithAsi`/`parseProgramWithOptions`), `ScopeAnalyzer`, `BytecodeEmitter` | `abi_value`, `abi_ir` | `zparser`, `zstatements`, `zfunctions` | `zint_compile_script`, `zint_compile_module`, `zint_compile_eval`, `zint_free_chunk`, `zint_disassemble` (reciben `*const ZIntAlloc` desde `runtime.o` para auditoría 0-leaks en `std.testing.allocator`) → `*ChunkHandle` | Sí |
| **`bytecode.o`** | `bytecode/vm.zig` (`vmCall`, `vmExecLoop`, `VmGeneratorFrame`, `PropIC`, `global_cache`, `obj_pool`/`arr_pool`, upvalues, fast-call `NativeFastFn`, helpers `jit*`) | `abi_value`, `abi_ir`, `abi_rt`, `abi_jit` | `zvalue`, `zobject`, `zarray`, `zstring` *(hot-paths)* | `zvm_exec_chunk`, `zvm_call_closure`, `zvm_resume_generator`, `zvm_mark_active_roots`, `zvm_clear_caches`, `zvm_fill_jit_helpers` | Sí |
| **`runtime.o`** *(+ builtins en Fase 1A; fallback AST temporal en Fases 1–3)* | `Interpreter` opaco, `Environment`, `Realm`, `AgentCluster`, `ModuleRecord`/`ModuleNamespace`, GC (`interpreter_gc.zig`, `persistent_roots`, `ObjectSlots.native_external`), propiedades (`interpreter_props.zig`, `property_desc.zig`), `coercion.zig`, `inspect.zig`, `runEventLoop`, `ZIntHostApi`, entradas unificadas | `abi_value`, `abi_rt`, `abi_jit` **(NO importa `abi_ir`)** | `zvalue`, `zobject`, `zarray`, `zstring`, `zmap`, `zset`, `zbigint`, `zbuffer`, `zerror`, `zsymbol`, `zdate`, `znumber`, `zmath`, `zurlcode`, `zregex` *(+ AST solo hasta Fase 4)* | `zrt_*`, `zrt_host_api()`, `zrt_fill_jit_layout`, `zobject_next_shape_id` | **No (`cached`)** |
| **`jit.o`** | `jit/{baseline,whole_fn,fast_int_ascii,osr_analysis,osr_emit*,jit_common,masm,abi,*_asm,code_memory}.zig` | `abi_value`, `abi_jit` **(NO importa `abi_ir` ni `abi_rt`)** | Ninguno | `zjit_init`, `zjit_compile_fn`, `zjit_compile_osr`, `zjit_free_code` | **No (`cached`)** |
| **`bridges.o`** *(y opcional `builtins.o` en Fase 1B)* | `temporal_*`, `json_*`, `yaml_*`, `toml_*`, `args_builtins`, `crypto_builtins`, `voca_builtins` *(y `*_builtins.zig` si Fase 1B)* | `abi_value`, `abi_rt` | `ztemporal`, `zjson`, `zyaml`, `ztoml`, `zargs`, `zvoca`, `zcrypto` | `zbr_install_*`, `zbr_temporal_format_inspect` *(y `zbi_install_globals` si Fase 1B)* | **No (`cached`)** |
| **Plugin externo (`.a` / `.so`)** | Compilado fuera del repo (Zig/C/C++/Rust, ej. plugins de `z-run`) | `abi_value`, `abi_rt` (`ZIntHostApi`) | Ningún crate del motor | `pluginInit(rt: *RtHandle, api: *const ZIntHostApi)` | **No (nunca)** |

### DAG de compilación

```mermaid
flowchart TD
    V["abi_value"] --> AST["ast_compiler.o"]
    IR["abi_ir"] --> AST
    V --> VM["bytecode.o"]
    IR --> VM
    RTABI["abi_rt"] --> VM
    JABI["abi_jit"] --> VM
    V --> RT["runtime.o"]
    RTABI --> RT
    JABI --> RT
    V --> JIT["jit.o"]
    JABI --> JIT
    V --> BR["bridges.o (+ opcional builtins.o)"]
    RTABI --> BR
    V --> PLG["Plugin externo (.a / .so)"]
    RTABI --> PLG
    AST & VM & RT & JIT & BR --> OUT["libzinterpreter.a / tests / libzrun-core.a"]
```

*(A nivel de compilación es un DAG estricto. Las llamadas `runtime.o` ↔ `bytecode.o` / `jit.o` / `bridges.o` se resuelven en enlace vía `extern fn`; los plugins externos invocan `runtime.o` vía `ZIntHostApi`.)*

---

## 2. Invariante de dueño único de estado global entre `.o`

En Zig, todo `var` / `threadlocal var` sin `export` se instancia por separado en cada unidad `.o`. Estado global auditado sobre las versiones exactas de `build.zig.zon`:

| Crate / Módulo | Globals / `threadlocal` encontrados | Regla de dueño único y blindaje |
|---|---|---|
| `z-object` (`v0.2.3`) | `zobject.zig::global_shape_counter` (`std.atomic.Value(u32)`) | Agregar opción `-Dexternal-shape-counter=true` en `z-object` (default `false` para preservar builds/tests standalone). Con `true`, `ZObject::nextShapeId` llama a `extern fn zobject_next_shape_id() callconv(.c) u32`. El único `export fn zobject_next_shape_id` vive en `runtime.o`. *(Descartado puntero inyectado porque el puntero global también se duplicaría por `.o`.)* |
| `z-interpreter` (`environment.zig`) | `environment.zig::env_struct_version` (`threadlocal var`) | Exclusivo de `runtime.o`; expuesto a `bytecode.o` y `jit.o` únicamente como `*const u64` en `abi_rt` / `JitRuntimeContext`. |
| `z-interpreter` (`jit/code_memory.zig`) | `code_memory.zig::tl_slabs` (`threadlocal var`) | Exclusivo de `jit.o`; `bytecode.o` libera bloques nativos vía `zjit_free_code` sin importar `code_memory.zig`. |
| `z-interpreter` (`bytecode/vm.zig`) | `obj_pool`, `arr_pool`, `tl_prop_ic`, `global_cache`, `global_version`, `tl_registers`, `tl_frames` | Exclusivos de `bytecode.o`; `global_version` se expone a `jit.o` vía `*const u64` en `JitRuntimeContext`. |
| `zvalue` (`v0.1.16`, inc. `rc.zig`) | **0** *(el `gc_hook` es campo por caja en `Rc(T)`)* | Seguro compartir entre `runtime.o` y `bytecode.o`. |
| `zarray` (`v0.2.2`), `zstring` (`v0.4.8`), `zsymbol` (`v0.1.0`) | **0** | Seguros compartir entre `runtime.o` y `bytecode.o`. |

---

## 3. Estrategia de `build.zig` y hot-paths

- **Objetos individuales con `b.addObject`:** cada unidad se compila una vez con sus módulos ABI específicos y se enlaza al producto final (`libzinterpreter.a` / ejecutable / tests) con `target_mod.addObject(obj)`.
- **Verificación incremental `zig build objs`:** instala los `.o` en `zig-out/obj/<unidad>.o`:
  ```bash
  zig build objs --summary all
  stat -c '%Y %n' zig-out/obj/*.o > /tmp/objs_before.txt
  # editar un archivo de bytecode.o o añadir un opcode >= 128 en abi_ir.zig
  zig build objs --summary all
  stat -c '%Y %n' zig-out/obj/*.o > /tmp/objs_after.txt
  diff -u /tmp/objs_before.txt /tmp/objs_after.txt
  ```
- **Test runner unificado:** reemplazar los 59 `b.addTest` en `build.zig` por **1 único binario** `tests/all_tests.zig` (con `-Dfilter=...`) enlazando los `.o` cacheados.
- **LTO en producción:** activar `want_lto = true` en `ReleaseFast` / `z-run` `lib-core` (habilita inlining cross-`.o` tanto para `builtins.o` si se ejecuta Fase 1B como para plugins estáticos `.a` contra `runtime.o`).
- **Frontera de rendimiento (hot vs cold):**
  - *Inlined dentro de `bytecode.o` (0 cruces `.o`):* `vmExecLoop`, aritmética/comparaciones numéricas, saltos, `load_local`/`store_local`, `load_upvalue`/`store_upvalue`, push/pop de `CallFrame` VM→VM, fast-call `NativeFastFn`, `obj_pool`/`arr_pool` (`deinitSlot`), `PropIC` hit directo sobre `ZObject`, `get_elem`/`set_elem` denso de `ZArray` y `global_cache` hit.
  - *Detrás de frontera `.o` (cold/out-of-line):* compilación AST→IR (`ast_compiler.o`), compilación JIT (`jit.o`; el código nativo corre por puntero directo `JitFn`/`OsrFn`), slow-paths de propiedades/coerciones/GC/excepciones (`runtime.o`), puentes (`bridges.o`) y builtins/plugins (invocados vía puntero).

---

## 4. Diseño de la Bytecode VM 100% ECMA-262 y desacople de `jit.o`

### Reutilización, eliminación y reemplazo
- **Se reutiliza:** `zparser`, `zstatements`, `zfunctions`, `zvalue`, `zobject` *(con `-Dexternal-shape-counter`)*, `zarray`, `zstring`, `zmap`, `zset`, `zbigint`, `zbuffer`, `zregex`, `ztemporal`, `zdate`, `zmath`, `znumber`, `zurlcode`; `interpreter_gc.zig`, `interpreter_props.zig`, `property_desc.zig`, `coercion.zig`, `module_namespace.zig`, `realm.zig`, `agent_cluster.zig`, `inspect.zig`; los `*_builtins.zig`; `jit/{masm,abi,*_asm,code_memory}.zig`.
- **Se elimina (Fase 4):** `interpreter_stmt.zig::evalBody`/`evalStatement`/`evalStatementList`, `interpreter_expr.zig::evalExpression`/`evalCall`/`evalTailExpression`, `interpreter_binding.zig::bindPattern`/`destructuringAssign` sobre AST, `interpreter_class.zig::evalPreparedFunctionBody`, `fiber.zig` para ejecución JS y el flag `CompileOptions::use_bytecode_vm`.
- **Se reemplaza:** `bytecode/codeblock.zig` → `abi_ir.zig` + `bytecode/emitter.zig` (0 `UnsupportedSyntax`) + `bytecode/vm.zig` (0 `UnsupportedOpcode`, 0 fallback al Tree-Walker).

### Decisiones para los 7 bloqueos estructurales
1. **Techo de 255 registros (`Opcode.wide`):** formato compacto de 32 bits (`u8 opcode, u8 a, u8 b, u8 c`) + prefijo `Opcode.wide` con operandos `u16` (hasta 65,535 registros, constantes y call sites) y `jump_wide` (`i32`). Elimina `TooManyRegisters` y límites `> 255` en `array_literal` y `call_sites`.
2. **Scopes léxicos por bloque y `for (let)` capturados (`UpvalueCell`):** `ScopeAnalyzer` asigna registro directo o `Rc(UpvalueCell)` (`{ val: JsBits, is_const: bool, is_tdz: bool }`). Bloques y `for (let ...)` / `for (const ... of ...)` capturados emiten `new_upvalue` (y `clone_upvalue` antes de `update` en `for` C-style, ECMA-262 14.7.4.3). Acceso O(1) con `load_upvalue`/`store_upvalue`. **GC obligatorio:** registrar cada celda en `interpreter_gc.zig::gc_registry` como `GcNode.upvalue_cell` vía `gcNewUpvalueCell`, trazar `Closure.upvalues[]` → `cell.val` en `markRoots`/`traceValueChildren`, y romper ciclos con `cell.val = JSValue.UNDEFINED` en `freeGarbageNode` (`collectGarbage`) y `freeAllGcNodes`.
3. **Clases, `super`, `home_object`, `#private` y static blocks:** el compilador emite `ClassBlueprint` donde constructor, métodos, accessors, field initializers y `static {}` blocks son `BytecodeFunc` normales. `Closure` guarda `home_object`, `private_brand` y `ctor_kind`; `CallFrame` guarda `new_target`. Opcodes: `define_class`, `super_call`, `super_get_prop`/`super_set_prop` (resolución dinámica de `[[HomeObject]].[[GetPrototypeOf]]()`), `get_private`/`set_private`/`in_private`/`install_private_brand`, `load_new_target`.
4. **`async/await` y generadores (`yield`/`yield*`):** frames suspendibles en heap `VmGeneratorFrame` (trazados por GC: `func`, `pc`, `regs[]`, `upvalues[]`, `pending_completion`, `disposables[]`, `state`). `yield`/`await` guardan estado y salen de `vmExecLoop` sin cambiar pila nativa (`fiber.zig` se retira de JS); `.next()`/`.throw()`/`.return()` y microtasks de `Promise` reanudan vía `zvm_resume_generator`. `yield*` se compila a bucle de opcodes con forwarding de `.throw()`/`.return()`.
5. **`try/finally` y `using` / `await using`:** reemplazar `setup_catch`/`end_catch` y `MAX_CATCH_HANDLERS = 64` por tabla estática `ExceptionRange` en `BytecodeFunc` (`start_pc`, `end_pc`, `handler_pc`, `kind: catch | finally | dispose`, `target_reg`), 0 costo en camino feliz. `try/finally` usa registro de completion pendiente + `finish_finally`. `using`/`await using` usan stack de disposables por frame con `add_disposable` y `dispose_scope(mark)` (sync/async con `SuppressedError` en `runtime.o`).
6. **`with` y `eval` directo:** flag `has_dynamic_scope` en `ScopeAnalyzer`. Si `false`: 0 overhead. Si `true`: materializa `EnvHandle` del frame; `push_with_env`/`pop_env`, `load_dynamic`/`store_dynamic`, y `direct_eval` compilando con `ast_compiler.o::zint_compile_eval` → `bytecode.o::zvm_exec_chunk`.
7. **Entrada unificada (scripts, ESM y multi-realm):** `run`, `runScriptFile`, `runPreload`, `evalLegacyScriptModule`, `evaluateModule`, `evalSource` y `evalShadowRealmSource` compilan vía `ast_compiler.o` y ejecutan en `bytecode.o`. Scripts/`--preload` mantienen `var`/`function` en `global_var_env`/`globalThis` y `let`/`const` en `script_env`; ESM enlaza `import`/`export` compartiendo `*UpvalueCell` (**live bindings** reales + TDZ) y compila TLA como `BytecodeFunc` async en `VmGeneratorFrame`; multi-realm guarda `realm: *RealmHandle` en `Closure`/`CallFrame` con swap en cruce de realm (eliminando `realms.items.len > 1` de `vm.zig::getBytecodeTarget`).

### Desacople de `jit.o`
- **`JitLayoutTable` + `JitHelperTable`:** `runtime.o` y `bytecode.o` calculan `@offsetOf` en `comptime` y entregan offsets + punteros `callconv(.c)` una sola vez vía `zjit_init`.
- **Partición `0..127` / `128..255` + lista blanca cerrada:** `jit.o` usa `abi_jit::JitOp` (`opcode: u8`) y constantes `OP_*` `0..127` (`0..64` activos, validadas por `comptime` asserts en `bytecode.o` contra `abi_ir::Opcode`). Todo `switch` en `jit/osr_analysis.zig` y `jit/whole_fn.zig` usa lista blanca explícita con `else => return false` / bailout.
- **Tests fuera de `jit.o`:** mover `src/jit/baseline_test.zig` a `tests/jit_baseline_test.zig` rompiendo el ciclo `jit/baseline.zig → baseline_test.zig → interpreter.zig`.

---

## 5. Plugins nativos "al metal" y motor de memoria compacta

### Bloque A — Frontera Plugin ↔ VM / JIT (`abi_value` + `abi_rt` + `runtime.o`)
1. **VTable versionada `ZIntHostApi`:** entregada a `pluginInit(rt, api)` con `abi_version` y `struct_size` para crecimiento aditivo seguro en `.a`, `.so` link-time y `dlopen` (Linux GNU, macOS, Windows), sin depender de `-rdynamic`.
2. **Fast-Call directo (`NativeFastFn`) con dos niveles de contrato GC:**
   - En `bytecode.o`: invoca directo pasando `&frame_regs[start]` (0 copias de args, 0 `retain`/`deinit`, 0 `nativeBridge`, 0 `clearGlobalCache` si `!mutates_env`).
   - En `jit.o`: `CallSiteCache` emite `call` nativo directo desde código OSR/JIT **sin bailout a la VM**, respetando dos flags separados en `abi_rt.zig::NativeFastFlags`:
     - **`no_gc`** (cómputo puro / primitivos / lectura de buffers; 0 alocaciones JS, 0 re-entrada a JS): `call` directo **sin spill** de registros CPU. Guard obligatorio en Debug: contador `rt.no_gc_depth: u32` + `std.debug.assert(rt.no_gc_depth == 0)` en toda fábrica `gcNew*` y en `zrt_call`/`zrt_construct`.
     - **`no_reenter_js`** (puede alocar valores JS, no ejecuta JS): el JIT vuelca registros vivos al `CallFrame` (`emitFlushCached`) antes del `call` y recarga después para que `collectGarbage()` vea todas las raíces sin UAF.
3. **Externals multi-plugin en `runtime.o`:** nueva variante `interpreter.zig::ObjectSlots.native_external` (`{ ptr, type_tag: u64, gen: u32, finalizer, finalizer_ctx }`) limpiada automáticamente en `interpreter_gc.zig::gcOnBoxDestroyed` y `deinit`. Múltiples plugins coexisten sin pisarse un único `host_box_destroy_fn` y sin propiedades ocultas `"\x00zrun_ext_*"`.
4. **GC Roots persistentes y Handle Scope:** `zrt_root_create`/`get`/`destroy` (`persistent_roots` freelist) y `zrt_scope_enter`/`leave` trazados en `interpreter_gc.zig::markRoots`.
5. **Batch `*_move` con contrato de error estricto:** `new_object_template`, `new_object_from_template_move` y `new_array_with_elems_move`. **Invariante ABI:** `runtime.o` **siempre asume ownership** de todos los `vals[0..count]` recibidos; si ocurre OOM o error a mitad del batch, `runtime.o` ejecuta `deinit` sobre los `vals[i]` no transferidos antes de retornar error (0 fugas en plugins).
6. **Zero-copy y superficie completa:** `get_buffer_view` (`ArrayBuffer`/`SharedArrayBuffer`/`DataView`/todos los `TypedArray`), `new_external_buffer` con finalizer, `define_prop`/`define_accessor`, `take_exception`/`clear_exception`, `construct`/`new.target`/`is_construct`, `new_promise`/`promise_resolve`/`promise_reject`/`enqueue_microtask` y `post_loop_task` (cola thread-safe hacia el hilo único del event loop). `Synthetic Native Modules` entra en **Fase 3D** (sobre `UpvalueCell` y el nuevo linker ESM) y `ExternalString` entra en **Fase 5** (junto con SSO en `z-string`).
7. **Límites duros documentados:** no existe `dlopen` de `.so` en binarios `musl` puramente estáticos (`-static`); no hay inlining cross-DSO en `.so` (solo en `.a` con `want_lto = true`); no se comparten structs Zig no-`extern` entre compilaciones independientes; `ZString` es solo lectura zero-copy (inmutable); prohibido llamar `abi_rt` desde hilos secundarios (solo `post_loop_task`) o re-entrar a JS desde finalizers de GC.

### Bloque B — Motor de memoria compacta (Fase 5)
Para cargas con 100k–1M objetos/strings JS (SQLite, DOM/HTML, JSON/Pug):
1. **Sacar hojas sin ciclos de `gc_registry`:** `ZString`, `ZSymbol`, `ZBigInt`, `ZDate`, `Regex` y `TemporalValue` dejan de llamar `gcTrack(v)` (compatible con `interpreter_gc.zig::freeAllGcNodes`, que ya libera hojas no registradas desde campos raíz vía `sweeper.value`). Elimina el 100% del tracking GC en strings sin añadir enlaces intrusivos a `ZString`.
2. **GC intrusivo solo para contenedores con ciclos:** reemplazar `AutoHashMap` de `gc_registry` por lista doblemente enlazada embebida en `Rc` únicamente para contenedores (`ZObject`, `ZArray`, `ZMap`, `ZSet`, `Callable`, `ZPromise`, `Proxy`, `ZError`, `UpvalueCell`, `VmGeneratorFrame`, `Environment`).
3. **`ZObject` inline-slot por Shape (8 B/slot):** descriptor de Shape compartida + array plano contiguo de `JsBits` (~56–64 B en 1 asignación frente a ~512 B con `Property` de 48 B + `ArrayHashMap`).
4. **`ZString` SSO + `ExternalString` (un único cambio en `z-string`):** strings cortos (≤ 15–23 B) inline dentro de `Rc(ZString)` (1 asignación en vez de 2) + variante externa inmutable con finalizer.
5. **Impacto real en `jit.o` vs plugins:** Fase 5 **sí actualiza el codegen de `jit.o` + `JitLayoutTable`** (stride de slots inline de 8 B en `PropIC` y branch SSO inline/heap al leer bytes de `ZString`); todos los **plugins externos permanecen 100% intactos sin tocar ni recompilar**.

---

## 6. Plan ejecutable por fases

### Fase 0 — Corte del build monolítico, 4 módulos ABI, `jit.o`, `bridges.o` y test runner unificado
- [x] Crear `src/abi/value_abi.zig` (incluyendo `ZIntAlloc`), `src/abi/rt_abi.zig` (incluyendo diseño base de `ZIntHostApi`, `ObjectSlots.native_external`, `persistent_roots`, handle-scope y `NativeFastFlags`), `src/abi/ir_abi.zig` y `src/abi/jit_abi.zig` como 4 módulos independientes en `build.zig`.
- [x] Añadir opción `-Dexternal-shape-counter=true` (default `false`) en `~/z-object` con `extern fn zobject_next_shape_id() callconv(.c) u32`.
- [x] Desacoplar `jit.o` con `JitLayoutTable`, `JitHelperTable`, `JitOp` (`0..127` / `0..64` activos) y lista blanca cerrada; mover `src/jit/baseline_test.zig` a `tests/jit_baseline_test.zig`.
- [ ] *(Diferido a Fase 1C sobre `ZIntHostApi`)* Desacoplar `bridges.o` eliminando `@import("interpreter.zig")` de `temporal_builtin_abi.zig`.
- [x] Unificar los 59 `test_files` en `tests/all_tests.zig` enlazando los `.o` + añadir step `zig build objs`.
- [x] **Criterio de cierre:** `zig build test` (Debug + ReleaseFast, 0 leaks) 100% verde; `zig build objs --summary all` confirma `jit.o` en `cached` al editar `bytecode/vm.zig`; `test-abi` y `test-jit` (incl. los 4 unit tests de `code_memory.zig`) en verde.

### Fase 1A — Partición en `ast_compiler.o`, `bytecode.o` y `runtime.o` *(CERRADA)*
- [x] Encerrar `zparser`/`zstatements`/`zfunctions` + `ScopeAnalyzer` + `BytecodeEmitter` en `ast_compiler.o` emitiendo `*ChunkHandle` POD (`abi_ir`), recibiendo `*const ZIntAlloc` desde `runtime.o` en `zint_compile_*`/`zint_free_chunk` para preservar detección de 0 leaks con `std.testing.allocator`.
- [x] Separar `bytecode.o` (`vm.zig`) y `runtime.o` (conservando builtins + fallback Tree-Walker y AST temporal hasta Fase 4; **sin importar `abi_ir`**).
- [x] Proveer el único `export fn zobject_next_shape_id` en `runtime.o` y pasar `env_struct_version` por `*const u64`.
- [x] **Criterio de cierre:** 3 objetos aislados (`jit.o`, `ast_compiler.o`, `bytecode.o`) en `zig build objs --summary all`, `abi_ir` eliminado del runtime (editar `ir_abi.zig` deja `jit.o` en `cached`), `ZIntAlloc` estable en `Interpreter`, exports `comptime` para `-Dfilter`, tiempo incremental medido de `bytecode.o` ~0.67s; `test` (Debug + ReleaseFast, 0 leaks) 100% verde.

### Fase 1B *(condicional según métricas de Fase 1A)* — Extracción de `builtins.o`
- [ ] Evaluar tiempo incremental al editar `runtime.o`; ejecutar solo si los ~22K LOC de builtins siguen siendo el cuello de compilación.
- [ ] Migrar `*_builtins.zig` a `abi_value` + `abi_rt` como `builtins.o` independiente.
- [ ] Activar `want_lto = true` en `ReleaseFast` y en `z-run` `lib-core`.
- [ ] **Criterio de cierre:** `builtins.o` en `cached` al editar `runtime.o`; benchmarks `ReleaseFast` sin regresión y Test262 100% verde.

### Fase 1C — Plugin Host ABI "al metal"
- [x] Implementar `ZIntHostApi` completa en `runtime.o`: `ObjectSlots.native_external`, `zrt_root_*`, `zrt_scope_enter`/`leave`, `define_prop`/`define_accessor`, `take_exception`/`clear_exception`, `construct`/`new.target`, `get_buffer_view` + `new_external_buffer`, `new_promise`/`promise_resolve`/`promise_reject`/`enqueue_microtask` + `post_loop_task` thread-safe. *(Pendiente `register_native_module` → Fase 3D.)*
- [x] Implementar batch `new_object_template` / `new_object_from_template_move` / `new_array_with_elems_move` con contrato de liberación OOM total en `runtime.o`.
- [x] Implementar `NativeFastFn` (`no_gc` sin spill + guard Debug `no_gc_depth == 0`, y `no_reenter_js` con `emitFlushCached`) en `bytecode.o` y `jit.o`. *(En `jit.o`: bailout seguro hacia `bytecode.o`.)*
- [ ] *(Diferido a Fase 1C-2 / próximo release)* Migrar `~/z-run/src/c_api.zig` como fachada delgada sobre `ZIntHostApi` y adaptar `~/z-run/build.zig` para enlazar `libzinterpreter.a` (los `.o`) con `-Dexternal-shape-counter=true` (sin duplicar mutadores de `zobject`) + activar `want_lto = true` en `ReleaseFast` para `.a`. *(Hoy `z-run` pinea el tarball remoto `v0.4.51`; al subir el tag recordar retirar `use_bytecode_vm` en `~/z-run/src/c_api.zig:298`.)*
- [x] **Criterio de cierre:** tests C-ABI (OOM en `new_object_from_template_move` y `new_array_with_elems_move`, GC forzado durante `no_reenter_js`, guard Debug `no_gc_depth == 0` en `gcTrack`/`collectGarbage`/`call`/`construct`, múltiples plugins en `ObjectSlots.native_external`, `new_promise` + `post_loop_task` desde hilo nativo secundario y 0 leaks en `std.testing.allocator`) añadidos en `tests/host_api_test.zig`.

### Fase 2 — Cobertura VM Trivial + Media + `Opcode.wide` + tabla `ExceptionRange` *(CERRADA)*
- [x] Implementar `Opcode.wide` y `jump_wide` eliminando límites `u8` de registros, constantes, `array_literal` y `call_sites`.
- [x] Reemplazar `setup_catch`/`end_catch` por tabla estática `ExceptionRange` e implementar `try/finally` *(nota: completion value de `try/catch` top-level resuelto en `emitter.zig`)*.
- [x] Implementar sintaxis Trivial: `switch_stmt`, `labelled`, `break`/`continue` con label, `debugger`, `+x`, `&&=`/`||=`/`??=`, `++`/`--` en `.member`, claves numéricas en object literal, comparación bool `<`/`>`.
- [x] **2-4a (Sintaxis Media — Parte 1):** `template_literal`, `tagged_template`, `bigint_literal`, `regex_literal`, `delete`, `instanceof`, `in`, optional chaining (`?.`).
- [x] **2-4b (Sintaxis Media — Parte 2):** elisiones/holes en arrays, `spread` (array/call/new/object), object literals avanzados (computed/`method`/`get`/`set`/`__proto__` vs `["__proto__"]`), destructuring en declaraciones y asignaciones (anidado/elisiones/defaults perezosos/rest/closures).
- [x] **2-4c (Sintaxis Media — Parte 3):** destructuring/defaults/rest en parámetros de función, `for..of` (`Symbol.iterator` + `IteratorClose`), `for..in`, `arguments`, `new.target`. *(Diferidos a Fase 3C/3D: `for await..of`, `import.meta`, `import()`.)*
- [x] **Criterio de cierre:** `jit.o` y `runtime.o` permanecen `cached` al añadir opcodes `128..255`; unit tests 100% verdes (Debug + ReleaseFast, 0 leaks).

### Fase 3 — Los 7 ejes estructurales en Bytecode VM
- [x] **3A-1 (Scopes dinámicos y `catch` destructuring):** `has_dynamic_scope` (promoción de locales a `Environment`), `with_stmt` (`push_with_env` / `zrt_with_check`), `direct_eval` (`zrt_direct_eval` leyendo y mutando locales reales) y `catch` destructuring.
- [x] **3A-2 (UpvalueCell ABI + GC):** `UpvalueCell` con `GcNode.upvalue_cell` en `gc_registry` y ruptura de ciclos `cell.val = JSValue.UNDEFINED` en `collectGarbage`/`freeAllGcNodes` + opcodes `load_upvalue`/`store_upvalue`/`new_upvalue`/`clone_upvalue` (`146..149`).
- [x] **3A-3 (Cierre 3A):** conectar emitter a `Environment` por iteración/bloque (`push_env_var`/`pop_env`) para `for (let)` por iteración (`for`, `for..of`, `for..in`) y capturas léxicas en bloques anidados con shadowing. *(Fase 3A 100% cerrada.)*
- [x] **3B-1 (Clases Parte 1):** `class` decl/expr, `constructor` (explícito y default), restricción sin `new` (`TypeError`), métodos + `static` + `get`/`set` + computed, `extends` + `super()`/`super.prop`/`super[k]`, `instanceof` y `new.target` (vía `define_class = 153` + `zrt_define_class` + `in_class_eval`).
- [x] **3B-2 (Clases Parte 2):** campos públicos/estáticos con inicializadores, `#private` (brand checks + `#x in obj`), `static { ... }` blocks y decorators Stage 3. *(Fase 3B 100% cerrada.)*
- [x] **3C-1 (Suspensión y generadores síncronos):** `VmGeneratorFrame` trazado por GC (con ruptura de ciclos y `zrt_vm_gen_*`), `yield_value = 167` y soporte de `function*` / `yield` / `yield*` (`.next`/`.return`/`.throw`/`for..of`/spread).
- [x] **3C-2 (Async):** `async function`, `async () =>`, `await`, `async function*` y `for await..of` (vía `make_closure` → `FiberState`/microtasks/`Symbol.asyncIterator`).
- [x] **3C-3 (Recursos — cierre 3C):** `using`/`await using` con `add_disposable` (`151`), `dispose_scope` (`152`), LIFO y `SuppressedError`. *(Fase 3C 100% cerrada.)*
- [x] **3D-1 (`import.meta` + `import()`):** `load_import_meta = 192`, `import_call = 193`, `zrt_eval_import_meta`, `zrt_eval_import_call` y `evalImportCallValues` compartida.
- [x] **3D-2 (`register_native_module`):** Synthetic Native Modules en `ZIntHostApi` / `interpreter_module.zig` (caché ESM, enraizado en GC).
- [x] **3D-3 (Entrada unificada bytecode):** helper `tryRunProgramBytecode` unificando `run()`, `runPreload()`, `runScriptFile()`, `evalLegacyScriptModule()` y `evalSource()` estricto (con fallback limpio ante `UnsupportedSyntax`/`UnsupportedOpcode`).
- [x] **3D-4 (`import.defer()`/`import.source()` + multi-realm `CallFrame`):** opcodes `import_call_defer = 194` y `import_call_source = 195`, `saved_realm`/`has_saved_realm` en `CallFrame` con `zrt_enter_fn_realm`/`zrt_restore_realm`.
- [x] **3D-5 (`emitModule` top-level ESM):** compilación bytecode del cuerpo top-level ESM síncrono (`zint_compile_module_ast` / `zvm_compile_module_ast` / `tryRunModuleBytecode`) operando directamente sobre `ModuleEnvironment` (live bindings reales, `this === undefined`, `strict = true`, `export default` vía `init_mode = 3`). *(Módulos con Top-Level `await` mantienen fallback controlado al path async/fiber de `execModuleStatements`.)*

**Fase 3D — CERRADA.** *(3D-1..3D-5 completados.)*
- [x] **Criterio de cierre:** `TreeWalkerFallbackStats` (`interp.tw_fallbacks`) instrumentado en todos los puntos de fallback + fix de parámetros capturados en `emitter.zig` → `tw_fallbacks.total() == 0` en el test de cierre de Fase 3 (Debug + ReleaseFast, 0 leaks, incluyendo closures recursivos, `runPreload`/`runScriptFile`/`evalSource` y módulos ESM). *(Pendiente de Fase 4: `module_tla`, `fn_class_context` y eliminación definitiva del Tree-Walker y tests `use_bytecode_vm = false`.)*

### Fase 4 — Eliminación del Tree-Walker y re-validación final *(CERRADA)*
- [x] **Fase 4A Paso 1 (`eb5be6f`):** cableados opcodes `super`/`#private` (`154..159`) en `rt_abi.zig`, `interpreter_runtime.zig`, `codeblock.zig`, `vm.zig`, `emitter.zig` y stubs de `bytecode/root.zig`; funciones con contexto de clase ejecutan en VM con `Environment` hijo GC (`ce.escaping = true`).
- [x] **Fase 4B-1 (`74ecda3`):** soporte de `spread` en optional calls (`a?.b(...x)`) vía `.call_spread`, limpieza de ramas muertas de spread y `delete super.x` → `throw_value` (`ReferenceError`).
- [x] **Fase 4B-2a (`520b6dc`):** computed member targets en array destructuring assignment (directo, con default y `...rest`).
- [x] **Fase 4B-2b (`fb84a5c`):** `break`/`continue` con label cruzando 1 o más `finally` (`PendingTarget` en `FinallyCtx` y `emitFinallyPendingTargets`).
- [x] **Fase 4B-2c (`cfb9dae`):** `let`/`const`/`class` no capturados dentro de `switch` (reseteo TDZ por `case`).
- [x] **Fase 4B-2d (`ee3d3c7`):** `env_depth` en `ExceptionRange` (16 B) y `CallFrame` (`@sizeOf == 64`), desenrollado vía `zrt_pop_env` en `handleJsThrow` y levantados los 3 guards `try_depth > 0`.
- [x] **Fase 4B-3a (`6e049fa`):** `catch_env_mark` + `pop_env` en `emitCatchBindingAndBody` y levantados los 2 guards de `catch` shadowing.
- [x] **Fase 4B-3b (`bac0cf2`):** `addConstantWide` (`u16`) en `emitConstant` vía `emitOpWide(.load_const)` y `.load_arguments` en `arguments()`.
- [x] **Fase 4B-3c (`1501077`):** computed member targets en object destructuring (orden ECMA-262 `evalKey,getSrc,toKey`) y `typeof arguments`.
- [x] **Fase 4A Paso 2 (`b894255`, `48669bb`):** `static {}` blocks, instance/static fields (con reset de `new.target`), `extends`, claves computadas y decorators ejecutados en bytecode.
- [x] **Fase 4A Paso 3 (`ab46a64`):** `evalExprBytecode` compartido en `interpreter_runtime.zig` y `import()` dinámico migrado (`specifier` y `options`).
- [x] **Fallbacks sync cerrados (`8c94f87`, `d83b7b1`, `a3a459b`):** `super(...spread)` vía centinela `op.c == 255` en `.super_call`, `using` síncrono en `switch` y bindings capturados con TDZ en `switch` (bit `2` en `zrt_push_env_var`).
- [x] **Fase 4C-1 (`f6b51b9`, `0ed0f7d`):** `async` / `await` en bytecode (`await_value = 168`, `zvm_resume_generator`, `AsyncVmCtx` trazado por GC, `runAsyncFunctionBytecode`, `zvm_clear_call_target_caches` en `collectGarbage()` y guarda `!is_async and !is_generator` en `invokeFunctionNode`).
- [x] **Fase 4C-2 (`9b51d20`, `477661a`, `8a8422a`):** generadores síncronos en bytecode (`yield_value = 167`, `executing` guard, `vmGeneratorStep`, `makeGeneratorObjectBytecode`, `.return(v)` a través de `finally`/`using`/`IteratorClose` vía `op.c = 1` + `iter_close_stack`, y `yield*` vía `op.c = 2` + `out_status == 3`).
- [x] **Fase 4C-3 (`9702aa0`, `6394f50`, `12ff804`, `93102fe`):** `await using` (`AsyncDisposeCtx` + `zrt_dispose_scope_async`), `for await..of` (`AsyncFromSyncIterator` + `zrt_async_iter_*` + bucle `handleJsThrow` en `vmResumeGenerator`), `async function*` (`AsyncVmGenCtx`, cola FIFO `.next/.return/.throw`, `out_status = 4` para `await`, `return <expr>` awaited) y `async yield*` (`emitYieldStar` async sin desenvolver `inner_res.value` + `asyncFromSyncReturnNative`).
- [x] **Fase 4D-1 (`5985757`, `d396222`):** `for (using/await using .. of)` (sync y async), refinado `exprContainsFunctionCapturing` / `exprContainsFunctionCapturingBindings`, `delete ident` strict y `delete obj.#x` (`SyntaxError` vía `throw_value b = 3|4`).
- [x] **Fase 4D-2a (`2151693`):** `prepareBytecodeClassEnv` (`super_proto`/`home_object`/`private_ctx` en `runAsyncFunctionBytecode` y `make*GeneratorObjectBytecode`), levantado guard `has_super` y `eval` en método de objeto literal.
- [x] **Fase 4D-2b (`676c7e3`):** `needs_arguments` en async/generadores (`VmGeneratorFrame.args` + `zrt_vm_gen_args`) y parámetros no simples en `function*`/`async function*` (prólogo síncrono con `.yield_value` inicial + lectura de `fn.prototype` tras el prólogo).
- [x] **Fase 4D-3a (`0edc29b`):** Top-Level `await` en módulos (`emitModule` detecta `await`/`for await`/`await using` top-level → `tryRunAsyncModuleBytecode` vía `AsyncVmCtx` + `owns_block`) y evaluación inline en bytecode de cabeceras de `class` con `await` (`decorators`, `superclass`, `el.decorators`, `el.key.computed` → `zrt_define_class_vals` con centinela `op.c = 255`, sin fallback).
- [x] **Fase 4D-3b (`890de32`):** `evalIndirectParsed` no-strict (`hoist_env = false`), `evalSourceImpl` direct `eval` (`hoist_env = true`) y `evalScriptSource` (`hoist_env = true`) enrutados por `tryRunProgramBytecode`.
- [x] **Fase 4D-3c-1 (`ad3cb45`):** eliminados los 6 guards de `scope_analyzer.zig` (`function_declaration` en bloque, `checkSubStatementAllowed`, `using`/`await_using`, `labelled`+`function_declaration`, `markCaptured` sobre `class`/`catch_binding`), `emitFunctionDeclaration` con `scope_depth > 0`, `using`/`await using` top-level en `emitBody`, `isEmptyCompletionBlock` (`UpdateEmpty`) y `emitAsyncDisposeScope` sin tick extra cuando `disposables.items.len == 0`.
- [x] **Fase 4D-3c-2 (`8894d79`):** `paramEnv` aislado para defaults de parámetros con closures, `CreatePerIterationEnvironment` exacto (ECMA-262 14.7.4.3) en `for (let)`/`for..in`/`for..of`/`for await..of`, y eliminados `exprContainsFunctionCapturing`/`Bindings`.
- [x] **Fase 4D-4a + Lotes 1–6 (sin commit aún — 100% bytecode VM en Test262):** eliminados fallbacks al tree-walker y `fiber.zig` en ejecución JS/TLA; cerrados `Fase B2` (env `using` compartido y balance `pop_env`), `Phase 8.2` (`encodeURI`/`encodeURIComponent` fuera de `call_ptr` cross-`.o`) y todos los grupos **G01–G14** (incl. `allocCapturedEnv` en `vmResumeGenerator`, `.wide` `u16` en `emitter.zig`/`vm.zig`, `script_completion_reg` `UpdateEmpty`, `yield*` / `%AsyncFromSyncIteratorPrototype%`, `paramEnv` vs `varEnv`, `analyzeWithStrict` / bit 0 de `fn_node_ptr`, `TDZ_THIS_BITS` en `.load_this` + `emitSuperKeyReg` ECMA-262 13.3.7.1, `super()?.a` en `emitOptionalChain`, `isCmpRegLiveAtTarget` en `fuseCmpJumps` y fallback `update_step` en `Math/sqrt/results.js`). **`zig build test` y `zig build test-jit` en verde; Test262: `45,638 / 45,639 PASS (100.0%)`, `0 FAIL`, `0 CRASH`, `1 TIMEOUT`, `1,742 SKIP`.**
- [x] *(Diferido/omitido por decisión del usuario)* Investigar y resolver el único `TIMEOUT` restante en Test262 (`test/built-ins/Array/prototype/sort/stability-2048-elements.js`).
- [x] Hacer commit/push de Fase 4D-4a + Lotes 1–6 (checkpoint `feat(vm): 100% bytecode VM parity — Test262 45638/45639 PASS (0 FAIL)` en `feat/phase4-remove-tree-walker`).
- [x] Eliminar `evalBody`, `evalStatement`, `evalStatementList`, `evalExpression`, `evalCall`, `evalTailExpression`, `evalPreparedFunctionBody`, ruta JS de `fiber.zig` y flag `use_bytecode_vm`. *(Verificado con `zig build test`, `zig build test-jit` y Test262 `45,638 / 45,639 PASS`, `0 FAIL`, `0 CRASH`, incluyendo el fix de `super?.` en `optional-chaining` y la poda de ~4.6K líneas muertas; `fiber.zig` solo se conserva para `fromAsyncFiberEntry` de `Array.fromAsync`.)*
- [x] **Corte 1 desacople AST de `runtime.o`:** eliminados los 7 imports muertos de `zparser`/`zstatements`/`zfunctions` (`builtins.zig`, `interpreter_binding.zig`, `interpreter_gc.zig`, `interpreter_expr.zig:22`) e introducido `coercion.BinaryOp` propio en `runtime.o` (`coercion.zig`, `interpreter_support.zig`, `interpreter_expr.zig`, `interpreter_runtime.zig`). Imports AST fuera de `src/ast_compiler/`: `25 → 16` (`zig build test` y `zig build test-jit` en verde).
- [x] **Corte 2 (rama `feat/phase4-decouple-runtime-ast`, Pasos 2.0–2.4: `fbab1f6`, `1fdef1e`, `5f05f3f`, `848aef4`):** nuevo módulo hoja `abi_fe` (`src/abi/frontend_abi.zig`, solo importa `abi_value`) y `src/ast_compiler/frontend.zig`; eliminados los últimos imports de `zparser`, `zstatements` y `zfunctions` de `runtime.o`, `bridges.o` (`temporal_builtin_mod`) y targets de test en `build.zig` (**0 imports AST fuera de `src/ast_compiler/`**). Verificado con `zig build objs --summary all`, `zig build test`, `zig build test-jit` y `zig build test-abi` en verde.
- [x] Limpiar de `~/z-run/build.zig` cualquier referencia residual a `zinterpreter_module.import_table.get("zfunctions")`. *(Eliminadas las 2 refs en `~/z-run/build.zig:140-144,515-518` y adaptado `failureLabel` en `~/z-run/src/zrun.zig:170-185` sin `@import("zfunctions")`; pendiente `git commit` en `~/z-run`.)*
- [x] Re-validar whole-fn + OSR JIT (`tests/jit_baseline_test.zig`) sobre el formato `BytecodeFunc` final. *(Incluido vía `tests/all_tests.zig:64` dentro de `zig build test`, 100% en verde tras Step 2.4.)*
- [x] **Criterio de cierre:** `evalBody|evalStatement|evalExpression` = **0 coincidencias** en `src/`; `UnsupportedSyntax`/`UnsupportedOpcode` conservados únicamente como señales internas defensivas (0 fallbacks al tree-walker); aislamiento de caché verificado con `zig build objs --summary all` + `stat`/`diff` al tocar `src/abi/ir_abi.zig` (`jit.o` `cached` en 6 ms; solo recompilan `ast_compiler.o` y `bytecode.o`); `zig build test`, `zig build test-jit`, `zig build test-abi` y Test262 (`0 FAIL`, `0 CRASH`) en verde. *(Los `3 TIMEOUT` en Test262 [`Array`, `TypedArray`, `decodeURIComponent`] quedan como seguimientos de rendimiento fuera de Fase 4.)*

### Fase 5 — Motor de memoria compacta (rendimiento "al metal" en objetos y strings) *(CERRADA)*
- [x] **Corte 5A — Baseline + hojas puras fuera de `gc_registry`:** añadir benchmark reproducible `bench/mem_compact_bench.zig` (`zig build bench-mem` con `CountingAllocator` sobre 100k filas, 200k strings cortos y GC sweep con 100k objetos + 500k strings) y sacar únicamente las hojas puras sin side-tables (`ZString`, `ZSymbol`, `ZBigInt`) de `gcTrack`/`gcAdoptTree`/`Marker.value` manteniendo `Regex`, `ZDate` y `TemporalValue` rastreados; validar multi-realm `well_known_symbols`, `gc_variant_coverage_test.zig` y `refcount_test.zig` (Debug + ReleaseFast + `test-abi` 100% PASS, 0 leaks). Baseline (`zig build bench-mem -Doptimize=ReleaseFast`): `rows_100k_js_literal`: `2,303,286 allocs`, `79.20 MiB peak`, `151.38 MiB total`, `154.33 ms` | `rows_100k_template_move`: `400,025 allocs`, `77.60 MiB peak`, `80.72 MiB total`, `53.06 ms` | `short_strings_200k_sso`: `3,203,261 allocs`, `0.29 MiB peak`, `130.85 MiB total`, `211.95 ms` | `gc_sweep_100k_obj_500k_str`: `16 allocs`, `1.69 MiB peak`, `2.25 MiB total`, `1014.82 ms`.
- [x] **Corte 5B — `LeafRc` + GC intrusivo en contenedores (`z-value` + `z-interpreter`):** separar `LeafRc(T)` (-16 B por `ZString`/`ZSymbol`/`ZBigInt`) de `Rc(T)` de contenedores con cabecera intrusiva `GcLink`, añadir `ctx_kind: u8` en `zvalue.Callable` y reemplazar `AutoHashMap` de `gc_registry`, `marker.reached` y `garbage`. *(Verificado con Debug + ReleaseFast + `test-abi` 100% PASS, 0 leaks; `zig build bench-mem -Doptimize=ReleaseFast`: `gc_sweep_100k_obj_500k_str`: `1014.82 ms → 11.97 ms` (84.8x), `1.69 → 0.87 MiB peak` | `rows_100k_template_move`: `53.06 ms → 24.10 ms` (2.2x), `80.72 → 75.23 MiB total` | `short_strings_200k_sso`: `130.85 → 112.46 MiB total` (`LeafRc` -16 B) | `rows_100k_js_literal`: `79.20 → 76.86 MiB peak`, `151.38 → 138.28 MiB total`. Nota: `build.zig.zon` mantiene `.path = "../z-value"` temporalmente hasta cerrar 5D y publicar tags de `z-value`/`z-string`/`z-object`.)*
- [x] **Corte 5C — `ZString` SSO (32 B, ≤ 23 B inline) + `ExternalString` + `jit.o` string branch (`z-string` + `z-value` + `z-interpreter`):** layout de 32 B sin punteros auto-referenciales + `ExternalString` con finalizer; inyectar `zvalue_module.addImport("zstring", zstring_module)` en `build.zig`; añadir `new_external_string_utf8` al final de `ZIntHostApi` (+ tests C-ABI, 0 leaks); añadir `emitLoadStringPtrAndLen` en `jit.o` (`jit_common.zig`, `fast_int_ascii.zig`, `osr_emit_ops.zig`). *(Verificado con Debug + ReleaseFast + `test-abi` 100% PASS, 0 leaks; `zig build bench-mem -Doptimize=ReleaseFast`: `short_strings_200k_sso`: `3.20M → 2.00M allocs`, `112.46 → 73.60 MiB total`, `223.05 → 136.62 ms` | `rows_100k_js_literal`: `2.30M → 1.70M allocs`, `76.86 → 73.72 MiB peak`, `168.72 → 135.84 ms` | `rows_100k_template_move`: `400k → 300k allocs`, `75.23 → 72.10 MiB`, `24.10 → 21.22 ms` | `external_strings_200k`: `400k allocs`, `16.78 MiB total`, `10.89 ms` | `gc_sweep_100k_obj_500k_str`: `11.36 ms`. Nota: `build.zig.zon` mantiene `.path = "../z-string"` y `"../z-value"` temporalmente hasta cerrar 5D y publicar tags.)*
- [x] **Corte 5D — `ZObject` Fast Shapes (`inline_slots: [4]JSValue` + `ext_slots` de 8 B + Dictionary fallback) + `TemplateHandle` O(1) + `jit.o` slot codegen (`z-object` + `z-value` + `z-interpreter`):** tabla de Shapes intrusiva y refcounted por hilo/runtime (`ShapeThreadState` + `ShapeCachePin`, compartida entre `runtime.o` y `bytecode.o` vía `zobject_thread_shape_state`) + `ZObject` de 104 B con slots planos de 8 B (`inline_slots: [4]T` sin auto-punteros + `ext_slots` contiguo `8..64`); migrados `PropIC` en `vm.zig`, `new_object_template`/`new_object_from_template_move` O(1) en `host_api.zig` y accesos de 8 B en `osr_emit.zig`/`osr_emit_ops.zig`/`fast_int_ascii.zig`/`baseline.zig`. *(Verificado con Debug + ReleaseFast + `test-abi` 100% PASS, 0 leaks; Test262: `45,637 / 45,639 PASS`, `0 FAIL`, `0 CRASH`, `2 TIMEOUT`; `zig build bench-mem -Doptimize=ReleaseFast`: `rows_100k_template_move`: `400k → 200k allocs`, `77.60 → 22.51 MiB`, `53.06 → 8.24 ms` (6.4x) | `rows_100k_js_literal`: `2.30M → 1.10M allocs`, `79.20 → 22.77 MiB peak`, `154.33 → 112.45 ms` | `short_strings_200k_sso`: `3.20M → 2.00M allocs`, `130.85 → 73.60 MiB`, `211.95 → 134.33 ms` | `external_strings_200k`: `400k allocs`, `16.78 MiB`, `9.90 ms` | `gc_sweep_100k_obj_500k_str`: `1014.82 → 12.18 ms` (83.3x), `1.69 → 0.87 MiB`. Nota: `build.zig.zon` mantiene `.path` locales hasta publicar tags de `z-object`/`z-string`/`z-value`.)*
- [x] **Criterio de cierre:** plugins externos precompilados sobre `ZIntHostApi` corren sin tocar ni recompilar 1 línea; 100% unit tests + Test262 (`45,637 / 45,639 PASS`, `0 FAIL`, `0 CRASH`, `2 TIMEOUT`, 0 leaks); benchmark `zig build bench-mem` (100k filas/objetos + 200k strings cortos + sweep 100k/500k) validado (`6.4x` en `rows_100k_template_move`, `83.3x` en `gc_sweep`).
