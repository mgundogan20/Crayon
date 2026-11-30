; Random direction in the cone of half-angle acos(limit.x) around the unit
; direction in r8, mirroring direction_perturber (FakePGA.PerturbDirection with
; an orthonormal basis), step for step:
;   cos(theta) = u (1 - c) + c,  sin(theta) = sqrt(max(0, 1 - cos^2))
;   t = normalize(a x n), a = (0, 1, 0) if |n.x| > 0.9, else (1, 0, 0);  b = n x t
;   result = b (sin sin(phi)) + (n cos(theta) + t (sin cos(phi)))
; Random numbers (two RANDs):
;   u = (r & 0x7FFFFF | 0x3F800000) - 1, the old "1.mantissa" uniform in [0, 1)
;   phi index = IMULHI(r, 1024) = r[15:6] (the old path took r[31:22]; the ISA has
;   no shifts); cos/sin(phi) come from the angle table (LOAD angle).
; In: r8 = n (unit), r9.x = c (cos of the largest angle). Out: r15.
; Uses r10-r15 and f6, and leaves the record buffer holding the angle record:
; an including program must repeat its .record directive afterwards.
; Contains no labels, so it can be included more than once.

.record angle
        RAND      r10
        IAND      r10, r10, #int(0x007FFFFF)
        IOR       r10, r10, #int(0x3F800000)
        SUB       r10, r10, #1                  ; u
        SUB       r15.x, #1, r9.x               ; 1 - c
        MUL       r11.x, r10.x, r15.x
        ADD       r11.x, r11.x, r9.x            ; cos(theta)
        MUL       r15.x, r11.x, r11.x
        SUB       r15.x, #1, r15.x              ; 1 - cos^2 (rounding can make it slightly negative)
        MAX       r15.x, r15.x, #0
        SQRT      r11.y, r15.x                  ; sin(theta)

        RAND      r10
        IMULHI    r10.x, r10.x, #int(1024)
        LOAD      angle, r10.x                  ; (cos phi, sin phi)

        MAX       r15.x, r8.x, -r8.x            ; |n.x|
        FLT       f6, #0.9, r15.x
        SEL       r12, f6, #(0, 1, 0), #(1, 0, 0)
        CROSS     r13, r12, r8, r15             ; tangent = a x n
        DOT       r15, r13, r13
        SQRT      r15, r15.x
        DIV       r15, #1, r15
        MUL       r13, r13, r15                 ; t
        CROSS     r12, r8, r13, r14             ; b = n x t
        MUL       r14.xy, r11.y, @cosine        ; (sin cos(phi), sin sin(phi))
        MUL       r15, r13, r14.x               ; t sin cos(phi)
        MUL       r10, r8, r11.x
        ADD       r15, r10, r15                 ; + n cos(theta)
        MUL       r10, r12, r14.y
        ADD       r15, r10, r15                 ; + b sin sin(phi)
