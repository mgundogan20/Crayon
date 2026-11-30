; Generate stage (roadmap step 7): the primary ray of one pixel, mirroring
; ray_generator (FakePGA.GeneratePrimaries) step for step:
;   delta = (x - x_resolution/2, y - y_resolution/2) * angle_step (the halves are
;   C# integer divisions, done in top; the subtraction is exact in float)
;   direction = normalize(forward + delta.x right + delta.y up)  (in that order)
;   perturbed by up to angle_step/2, cos ~ 1 - (angle_step/2)^2 / 2
; Then the path starts: origin = camera, ray_color = 1, accumulated = 0,
; bounce 0, trace = closest hit up to 1e10, and EXIT trace (Box's new entry).
; Samples per pixel (roadmap step 9): a finished path comes back to the sample
; entry (from Shade / Shadow done), which adds accumulated to sample_sum and
; counts it in path.y. After sample_count samples, accumulated = sample_sum *
; (1 / sample_count) and EXIT done (the output queue); otherwise the next sample
; starts. With one sample the result is accumulated exactly (0 + x, then x * 1).
; Slot fields in: pixel (written by ray_pipeline_controller).
; Uniforms: camera, angle_step, half resolutions, sample_count.

.program generate
.queue   trace  0
.queue   done   1

.alias pixel       r0
.alias deltas      r1
.alias scratch     r2
.alias unnormalized r3
.alias sum         r4
.alias path        r5
.alias color       r6
.alias normal      r8      ; perturb.inc input
.alias limit       r9      ; perturb.inc input
.alias perturbed   r15     ; perturb.inc output

.entry start
        SSTORE    sample_sum, #0
        MOV       path, #int(0)                      ; bounce 0, sample 0
        JMP       primary

.entry sample
        SLOAD     sum, sample_sum
        SLOAD     color, accumulated
        ADD       sum, sum, color
        SLOAD     path, path
        IADD      path.y, path.y, #1
        IEQ       f0, path.y, $sample_count.x
        BR        f0, average
        SSTORE    sample_sum, sum
        MOV       path.x, #int(0)                    ; the next sample starts at bounce 0

primary:
        SLOAD     pixel, pixel
        ITOF      deltas.x, pixel.x
        ITOF      scratch.x, $half_x_resolution.x
        SUB       deltas.x, deltas.x, scratch.x
        ITOF      deltas.y, pixel.y
        ITOF      scratch.x, $half_y_resolution.x
        SUB       deltas.y, deltas.y, scratch.x
        MOV       deltas.z, #0.5
        MUL       deltas, deltas, $angle_step.x      ; (delta_x, delta_y, angle_step / 2)

        MUL       scratch, $camera_right, deltas.x
        ADD       unnormalized, scratch, $camera_forward
        MUL       scratch, $camera_up, deltas.y
        ADD       unnormalized, scratch, unnormalized
        NORMALIZE normal, unnormalized, scratch

        MUL       limit.x, deltas.z, deltas.z
        MUL       limit.x, limit.x, #-0.5
        ADD       limit.x, limit.x, #1               ; 1 - (angle_step/2)^2 / 2

.include "perturb.inc"

        SSTORE    origin, $camera_origin
        SSTORE    direction, perturbed
        SSTORE    ray_color, #1
        SSTORE    accumulated, #0
        SSTORE    path, path
        SSTORE    trace, #(0, 1e10, 0)               ; closest hit (mode 0) up to 1e10
        EXIT      trace

average:
        ITOF      color.x, $sample_count.x
        DIV       color, #1, color
        MUL       sum, sum, color.x
        SSTORE    accumulated, sum
        EXIT      done
