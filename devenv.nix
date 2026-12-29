{ pkgs, inputs, ... }:
let
  blood = pkgs.stdenvNoCC.mkDerivation {
    pname = "blood";
    version = "0.0.26";
    src = pkgs.fetchurl {
      url = "https://github.com/anomalyco/blood/releases/download/v0.0.26/blood-0.0.26-macos-arm64.tar.gz";
      hash = "sha256-0FepiXMal11o2jIqXO5Ua3Lf9aBVOumn3wvzzb4r8Cg=";
    };
    sourceRoot = ".";
    dontFixup = true;
    installPhase = "mkdir -p $out/bin && cp -R . $out/toolchain && ln -s $out/toolchain/blood $out/bin/blood";
  };
  # Bloodshot lists its C/ObjC sources from its checkout root; stage it under bloodshot/ with matching pkg/.
  # Also expose a tiny 16-bit linear GPU-to-GPU Metal texture blit (`bloodshot_canvas_copy_mtl_texture`)
  # so OpenFX on Apple Silicon reads Bloodshot's finished RGBA16Float GPU texture directly with zero CPU readback.
  bloodshot = pkgs.runCommand "bloodshot" { } ''
    mkdir -p $out
    cp -R ${inputs.bloodshot-src}/src $out/src
    cp -R ${inputs.blood-src}/pkg $out/pkg
    chmod -R u+w $out
    rm -rf $out/src/cli $out/src/examples $out/src/bloodshot_tests.blood
    sed -i -e '/Batch { name: "leaf"/d' -e '/batches: \[/,$ s#"src/#"bloodshot/src/#g' $out/src/package.blood

    cat >> $out/src/mac/canvas_io_mac.m <<'EOF'

// Zero-copy GPU-to-GPU blit of the finished 16-bit linear float canvas into a caller-owned
// private MTLTexture on Apple Silicon (avoids 33 MB CPU readback and 8-bit sRGB quantization).
BLOODSHOT_EXPORT uint64_t bloodshot_canvas_copy_mtl_texture(uint32_t w, uint32_t h, uint64_t dst_tex_ptr) {
    pthread_mutex_lock(&bs_cv_mu);
    bool ok = false;
    @autoreleasepool {
        id<MTLTexture> dst = (__bridge id<MTLTexture>)(void *)(uintptr_t)dst_tex_ptr;
        if (!dst || !w || !h || dst.width != w || dst.height != h) {
            bs_cv_fail("GPU canvas Metal texture copy target mismatch");
        } else if (g_replay.draw || !g_cv.film_ready || !bs_cv_completed_locked() ||
                   g_cv.width != w || g_cv.height != h || !bs_cv_submit_locked()) {
            bs_cv_fail("GPU canvas has no completed linear float frame");
        } else {
            id<MTLTexture> src = bs_film_finished(&g_cv);
            if (!src || src.width != w || src.height != h) {
                bs_cv_fail("GPU canvas linear frame texture unavailable");
            } else {
                id<MTLCommandBuffer> cb = [bs_metal_queue() commandBuffer];
                id<MTLBlitCommandEncoder> blit = bs_metal_blit(cb, "bf gpu-to-gpu copy", bs_cv_err, sizeof(bs_cv_err));
                if (blit) {
                    [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                               sourceSize:MTLSizeMake(w, h, 1) toTexture:dst destinationSlice:0 destinationLevel:0
                        destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [blit endEncoding];
                    ok = bs_metal_finish(cb, "GPU canvas Metal texture copy failed", bs_cv_err, sizeof(bs_cv_err));
                }
            }
        }
    }
    pthread_mutex_unlock(&bs_cv_mu);
    return ok ? 1uLL : 0uLL;
}
EOF

    sed -i 's|fn canvas_negative(w:u32, h:u32, path:\[u8\]) -> u64 = "bloodshot_canvas_negative"|fn canvas_negative(w:u32, h:u32, path:[u8]) -> u64 = "bloodshot_canvas_negative"\n    fn canvas_copy_mtl_texture(w:u32, h:u32, dst_tex:u64) -> u64 = "bloodshot_canvas_copy_mtl_texture"|' $out/src/host/ffi/service.blood

    cat >> $out/src/host/capture/scene_reader.blood <<'EOF'

/// Render one frame on the Metal GPU and blit the finished 16-bit linear float texture directly
/// into `dst_mtl_tex` (an `id<MTLTexture>` pointer) with zero CPU readback.
pub fn SceneReader.render_mtl_texture<Rig: Painter>(
    mut reader: SceneReader, scene: Scene<Rig>, frame: u64, blur: BlurConfig, dst_mtl_tex: u64,
) needs { ui.WindowHost, Host } fails { Error } {
    reader.eval.stage.scene3d.capture_view = CameraView3D {}
    let spec = reader.spec
    let total = total_frames_for(scene.duration_ns, spec.fps)
    if frame >= total { fail err(ErrorKind.Cli, "source frame $frame outside [0,$total)") }
    let samples = match blur.mode {
        .Fixed { samples } => samples
        .Auto => SubSamples(1u8)
    }
    let prev_hash: Option<FrameHash> = .None
    let req = FrameRenderSpec { output: spec, frame, n_sub: samples, blur }
    try {
        let _ = render_frame_gpu(scene, req, mut reader.window, mut reader.eval, mut reader.post, mut prev_hash)?
        if Host.canvas_copy_mtl_texture(spec.width_px, spec.height_px, dst_mtl_tex) == 0 {
            fail err(ErrorKind.Host, host_err_text(HostErrorChannel.Canvas, "GPU Metal texture blit failed"))
        }
    } catch {
        Error { kind, detail } => fail err(kind, "frame $frame: $detail")
    }
}
EOF
  '';
in
{
  packages = [ blood pkgs.ffmpeg pkgs.jq ];
  # Bloodshot uses macOS Metal and CoreText, so compile with Apple's system toolchain.
  stdenv = pkgs.stdenvNoCC;
  apple.sdk = null;
  env.BLOOD_CC = "/usr/bin/clang";
  env.BLOOD_STD_STORE = "${blood}/toolchain/std-store";
  tasks."bloodshot:install" = {
    exec = "${pkgs.rsync}/bin/rsync -a --checksum --delete --chmod=u+w ${bloodshot}/ bloodshot/";
    before = [ "devenv:enterShell" ];
  };
}
