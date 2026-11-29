//! Single VALU instructions run on Metal as the title's shaders run there:
//! translated with the Metal settings, converted by MSC, dispatched through
//! `MetalBackend::run`. `victory_shader`'s `emit/valu_tests.rs` runs the same
//! kind of program on D3D12 (a card and WARP); Apple's GPU compiler can
//! differ from both where the console's result is not what a host function
//! gives (NaN and infinities, for one).

use super::*;
use victory_metal::ir::DescriptorEntry;
use victory_shader::native::RootType;

/// `s_mov_b32 s5, 0`; `s_load_dwordx4 s[8:11], s[4:5], 0`; `v_mov_b32 v1, s0`;
/// `body`; `buffer_store_dword v0, off, s[8:11], 0`; `s_endpgm`: the result
/// in v0 of `body` on the first root constant, stored to the table's buffer.
fn valu_program(body: &[u32]) -> Vec<u32> {
    let mut w = vec![0xBE85_0380, 0xF408_0202, 0xFA00_0000, 0x7E02_0200];
    w.extend_from_slice(body);
    w.extend_from_slice(&[0xE070_0000, 0x8002_0000, 0xBF81_0000]);
    w
}

/// [`valu_program`] as the console has it: wave32, one thread, four root
/// constants in s0..s3 and the table of one buffer view in s4.
fn valu_native(words: &[u32]) -> victory_shader::native::NativeProgram {
    use victory_shader::native::{ComputeIo, HwStage, NativeProgram, ResourceType, RootParam, StageIo, UsedResource};
    NativeProgram {
        stage: HwStage::Cs,
        wave64: false,
        vgprs: 8,
        layout: vec![
            RootParam { root: RootType::Constants, table_offset_dwords: 0, sgprs: 4, base_register: 0, user_data: 0, slot: 0 },
            RootParam { root: RootType::Table, table_offset_dwords: 0, sgprs: 1, base_register: 0, user_data: 4, slot: 1 },
        ],
        used: vec![UsedResource { kind: ResourceType::Uav, root: RootType::Table, table_offset_dwords: 0, lower_bound: 0, stride: 0, dwords: 4, user_data: 4, slot: 1 }],
        io: StageIo::Cs(ComputeIo { rsrc2: 5 << 1, threads: [1, 1, 1] }),
        code: words.iter().flat_map(|w| w.to_le_bytes()).collect(),
    }
}

/// Runs `body` (see [`valu_program`]) on Metal once for each input; the
/// dwords it stored.
fn run_on_metal(backend: &MetalBackend, body: &[u32], inputs: &[u32]) -> Vec<u32> {
    use windows_sys::Win32::System::Memory::{MEM_COMMIT, MEM_RESERVE, PAGE_READWRITE, VirtualAlloc};
    const BYTES: usize = 64 << 10;
    const SLOT: u32 = 4;
    victory_shader::emit::set_metal_host();
    let shader = victory_shader::emit::translate_native(&valu_native(&valu_program(body))).expect("translate");
    let (pso, conv) = backend.device.compute_pipeline_dxil(&shader.dxil, &root_params(&shader), &static_samplers(&shader)).unwrap();
    let mp = Arc::new(MetalCompute { cost_ns: Default::default(), name: "valu probe".to_owned(), pso, threadgroup: conv.threadgroup.map(u64::from), top_level: conv.top_level.clone() });
    let alloc = || {
        // SAFETY: fresh zeroed memory, never freed (test).
        let mem = unsafe { VirtualAlloc(std::ptr::null(), BYTES, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE) };
        assert!(!mem.is_null());
        // SAFETY: as above.
        (mem.cast::<u32>(), unsafe { backend.device.wrap(mem, BYTES as u64) }.unwrap())
    };
    let ((out, out_buf), (heap_mem, heap)) = (alloc(), alloc());
    // SAFETY: inside the heap allocation.
    unsafe { heap_mem.cast::<DescriptorEntry>().add(SLOT as usize).write(DescriptorEntry::buffer(out_buf.gpu_address, BYTES as u64)) };
    backend.chunks().residency().add(&[out_buf.handle(), heap.handle()]);
    backend.chunks().residency().commit();
    let mut got = Vec::new();
    for &input in inputs {
        // SAFETY: inside the allocation; no GPU work is running.
        unsafe { out.write(0xdead_beef) };
        let mut top = conv.top_level.clone();
        let mut tables = Vec::new();
        for (i, r) in root_layout(&shader).into_iter().enumerate() {
            match r {
                RootSlot::Constants(n) => {
                    let mut words = vec![0u32; n as usize];
                    for u in &shader.user_data {
                        words[u.index as usize] = match (u.root, u.slot, u.dword) {
                            (RootType::Constants, 0, 0) => input,
                            (RootType::Constants, 0, _) => 0,
                            (RootType::Table, 1, 0) => SLOT * 32,
                            other => panic!("unexpected user data {other:?}"),
                        };
                    }
                    assert!(top.set_constants(victory_shader::emit::USER_DATA_SPACE, 0, &words));
                }
                RootSlot::TableUav(1) => tables.push((top.offset_of(i).unwrap(), DescriptorEntry::buffer(out_buf.gpu_address, BYTES as u64))),
                RootSlot::Uav(s) if s == victory_shader::emit::SLOT_DIAG => assert!(top.set_u64(i, diag::gpu(backend))),
                other => panic!("unexpected root slot {other:?}"),
            }
        }
        let op = Arc::new(MetalOp::Dispatch(MetalCmd {
            pso: mp.clone(),
            heap: Some(heap.clone()),
            sampler_heap: Some(heap.clone()),
            top: top.bytes,
            groups: [1, 1, 1],
            tables,
            loop_counts: None,
            after_barrier: true,
        }));
        assert!(backend.run(&[op]), "submission failed");
        // SAFETY: the work is done.
        got.push(unsafe { out.read() });
    }
    got
}

/// `v_sin_f32` and `v_cos_f32` (angles in turns) on Metal: NaN and the
/// infinities give NaN as on the console, finite angles their sine and
/// cosine.
#[test]
fn v_sin_and_v_cos_f32_on_metal_keep_nan() {
    victory_metal::require_metal!();
    let _pool = victory_metal::Pool::new();
    let backend = MetalBackend::new().unwrap();
    let inputs = [0.0f32, 0.25, 255.25, f32::NAN, f32::INFINITY, f32::NEG_INFINITY];
    let bits: Vec<u32> = inputs.iter().map(|x| x.to_bits()).collect();
    // v_sin_f32 v0, v1 and v_cos_f32 v0, v1
    for (name, word, want) in [("v_sin_f32", 0x7E00_6B01u32, [0.0f32, 1.0, 1.0]), ("v_cos_f32", 0x7E00_6D01, [1.0, 0.0, 0.0])] {
        let got = run_on_metal(&backend, &[word], &bits);
        println!("{name}: {:?}", got.iter().map(|&b| f32::from_bits(b)).collect::<Vec<_>>());
        for (i, &g) in got.iter().enumerate() {
            let g = f32::from_bits(g);
            match want.get(i) {
                Some(&w) => assert!((g - w).abs() < 1e-5, "{name}({}) = {g}, want {w}", inputs[i]),
                None => assert!(g.is_nan(), "{name}({}) = {g}, want NaN", inputs[i]),
            }
        }
    }
}
