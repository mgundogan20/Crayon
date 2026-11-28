# Generates FPGA/docs/pipelines.svg: clock-by-clock stage charts of the traversal step pipelines
# and the shading pipeline. Cycle ranges are taken from the RTL (see comments). If stage timings
# change in rt_traversal.v, aabb_intersect_q16.v, moller_trumbore_q16.v, or rt_shade.v, update
# them here and run:  python FPGA/docs/gen_pipelines.py
import os
from xml.sax.saxutils import escape

W, H = 1200, 1110
out = []
def add(s): out.append(s)

COL = {
    'ctl': '#fefcbf', 'mem': '#e9d8fd', 'math': '#bee3f8', 'recip': '#fbd38d',
    'cmp': '#c6f6d5', 'wait': '#edf2f7', 'rng': '#fed7e2', 'out': '#e2e8f0',
}

def bar(x0, scale, y, c0, c1, h, color, label=None, below=None, bold=False, small=False):
    x = x0 + scale * c0
    w = scale * (c1 - c0)
    add(f'<rect x="{x:.1f}" y="{y}" width="{w:.1f}" height="{h}" rx="3" fill="{COL[color]}" stroke="#4a5568" stroke-width="0.8"/>')
    if label:
        fs = 10.5 if small else 11.5
        add(f'<text x="{x + w / 2:.1f}" y="{y + h / 2 + 4}" text-anchor="middle" font-size="{fs}" '
            f'{"font-weight=\"700\" " if bold else ""}fill="#1a202c">{escape(label)}</text>')
    if below:
        add(f'<text x="{x + w / 2:.1f}" y="{y + h + 13}" text-anchor="middle" font-size="10" fill="#4a5568">{escape(below)}</text>')

def ruler(x0, scale, y, n, step, top=True):
    add(f'<line x1="{x0}" y1="{y}" x2="{x0 + scale * n}" y2="{y}" stroke="#a0aec0" stroke-width="1"/>')
    for c in range(0, n + 1):
        x = x0 + scale * c
        major = c % step == 0
        add(f'<line x1="{x:.1f}" y1="{y - (5 if major else 2)}" x2="{x:.1f}" y2="{y}" stroke="#a0aec0" stroke-width="1"/>')
        if major:
            add(f'<text x="{x:.1f}" y="{y - 8}" text-anchor="middle" font-size="10" fill="#4a5568">{c}</text>')

def text(x, y, s, size=12, weight=None, color='#1a202c', anchor='start', italic=False, mono=False):
    attrs = f'font-size="{size}" fill="{color}" text-anchor="{anchor}"'
    if weight: attrs += f' font-weight="{weight}"'
    if italic: attrs += ' font-style="italic"'
    if mono: attrs += ' font-family="Consolas, Menlo, monospace"'
    add(f'<text x="{x}" y="{y}" {attrs}>{escape(s)}</text>')

def arrow(d, color='#2d3748', dash=False):
    add(f'<path d="{d}" fill="none" stroke="{color}" stroke-width="1.5" '
        f'{"stroke-dasharray=\"4 3\" " if dash else ""}marker-end="url(#a)"/>')

add(f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
    'font-family="Segoe UI, Helvetica, Arial, sans-serif">')
add('<defs><marker id="a" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" '
    'orient="auto-start-reverse"><path d="M0,0 L10,5 L0,10 z" fill="#2d3748"/></marker></defs>')
add(f'<rect width="{W}" height="{H}" fill="#ffffff"/>')
text(20, 30, 'Pipeline stages, clock by clock (100 MHz: 1 clock = 10 ns)', 19, 600)

# legend
lx = 640
for i, (k, name) in enumerate([('ctl', 'control / arbitration'), ('mem', 'memory read'), ('math', 'DSP arithmetic'),
                               ('recip', 'reciprocal / rsqrt'), ('cmp', 'compare / select'), ('wait', 'waiting')]):
    x = lx + (i % 3) * 185
    y = 14 + (i // 3) * 18
    add(f'<rect x="{x}" y="{y}" width="14" height="12" rx="2" fill="{COL[k]}" stroke="#4a5568" stroke-width="0.8"/>')
    text(x + 20, y + 10, name, 11, color='#2d3748')

# ---------------------------------------------------------------- panel A: traversal steps
add('<rect x="12" y="48" width="1176" height="318" rx="10" fill="none" stroke="#cbd5e0" stroke-width="1.2"/>')
text(26, 72, 'A. rt_traversal: one step of one ray (clock 0 = the arbiter picks the ray)', 15, 700)
text(26, 90, 'A ray needs many steps. After a step, its context is updated and it waits for the arbiter again; meanwhile other rays use the pipelines.', 11.5, color='#4a5568')
X0, S = 170, 23.5
ruler(X0, S, 118, 41, 5)
text(X0 - 10, 110, 'clock', 10, anchor='end', color='#4a5568')

# box step: grant 0, read context 1, node RAM 2-3, aabb 4-13 (offsets 4, x1/dir 5-8, scale/sign 9-10,
# interval 11-12, hit 13), completion 14, request registered 15 -> next grant at 16
y = 132
text(26, y + 15, 'box step', 13, 700); text(26, y + 29, '16-clock loop', 10.5, color='#4a5568')
bar(X0, S, y, 0, 1, 22, 'ctl'); bar(X0, S, y, 1, 2, 22, 'ctl')
bar(X0, S, y, 2, 4, 22, 'mem', '2 nodes', small=True)
bar(X0, S, y, 4, 5, 22, 'math')
bar(X0, S, y, 5, 9, 22, 'math', '× 1/dir', small=True)
bar(X0, S, y, 9, 11, 22, 'math', 'scale', small=True)
bar(X0, S, y, 11, 13, 22, 'cmp', 'interval', small=True)
bar(X0, S, y, 13, 14, 22, 'cmp')
bar(X0, S, y, 14, 15, 22, 'ctl'); bar(X0, S, y, 15, 16, 22, 'wait')
text(X0 + S * 0.5, y - 3, 'grant', 9, anchor='middle', color='#4a5568')
text(X0 + S * 1.5, y - 3, 'ctx', 9, anchor='middle', color='#4a5568')
text(X0 + S * 4, y + 35, 'slab tests, both children in parallel (aabb_intersect × 2)', 10, color='#4a5568')
text(X0 + S * 14.5, y - 3, 'next', 9, anchor='middle', color='#4a5568')
arrow(f'M{X0 + S * 16:.1f} {y + 11} H{X0 + S * 17.5:.1f}')
text(X0 + S * 17.7, y + 9, 'descend into the nearer child, push the farther one, or pop', 11, color='#1a202c')
text(X0 + S * 17.7, y + 23, '→ that ray can take its next step at clock 16', 11, color='#4a5568')

# triangle step: grant 0, ctx 1, triangle RAM 2-3, moller_trumbore 4-37 (s=o-v0 4, cross 5-8, p/q 9,
# dot products 10-13, sums/|det|/shift 14-17, 1/det 18-30, x1/det 31-34, scale/saturate 35-36, bounds 37),
# closest-hit read 38, update 39, request registered 40 -> next grant at 41
y = 196
text(26, y + 15, 'triangle step', 13, 700); text(26, y + 29, '41-clock loop', 10.5, color='#4a5568')
bar(X0, S, y, 0, 1, 22, 'ctl'); bar(X0, S, y, 1, 2, 22, 'ctl')
bar(X0, S, y, 2, 4, 22, 'mem', 'tri', below='triangle')
bar(X0, S, y, 4, 10, 22, 'math', 'p = d×e2, q = s×e1', small=True)
bar(X0, S, y, 10, 14, 22, 'math', 'det, u, v, t', small=True)
bar(X0, S, y, 14, 18, 22, 'cmp', 'scale det', small=True)
bar(X0, S, y, 18, 31, 22, 'recip', '1 / det  (rt_recip)')
bar(X0, S, y, 31, 35, 22, 'math', '× 1/det', small=True)
bar(X0, S, y, 35, 38, 22, 'cmp', 'inside?', small=True)
bar(X0, S, y, 38, 40, 22, 'cmp', 'best', small=True)
bar(X0, S, y, 40, 41, 22, 'wait')
text(X0 + S * 4, y + 35, 'Möller–Trumbore (moller_trumbore_q16, 34 stages)', 10, color='#4a5568')
text(X0 + S * 38, y + 35, 'keep nearest', 10, color='#4a5568')

# pop: grant 0, stack read 1, compare with best t / load node 2, request 3 -> next grant at 4
y = 260
text(26, y + 15, 'pop', 13, 700); text(26, y + 29, '4-clock loop', 10.5, color='#4a5568')
bar(X0, S, y, 0, 1, 22, 'ctl'); bar(X0, S, y, 1, 2, 22, 'mem'); bar(X0, S, y, 2, 3, 22, 'cmp'); bar(X0, S, y, 3, 4, 22, 'wait')
text(X0 + S * 4.5, y + 9, 'read the top of the ray’s stack; skip it if it is farther than the best hit,', 11)
text(X0 + S * 4.5, y + 23, 'otherwise it becomes the current node (or leaf)', 11)

text(26, 330, 'Every clock the engine can start one box step, one triangle step, and one pop, each for a different ray (round-robin over the 32 rays).', 11.5)
text(26, 348, 'Memory: node RAM ports A and B deliver both children at once; each stack entry already holds the decoded child pointers, so a pop never re-reads node RAM.', 11.5, color='#4a5568')

# ---------------------------------------------------------------- panel B: interleaving
add('<rect x="12" y="378" width="1176" height="210" rx="10" fill="none" stroke="#cbd5e0" stroke-width="1.2"/>')
text(26, 402, 'B. Why 32 rays: a new ray enters the box pipeline every clock, so the pipeline stays full while each ray waits on its own latency', 15, 700)
BX, BS = 170, 23.5
ruler(BX, BS, 432, 32, 4)
rays = 'ABCDEFGH'
for i, r in enumerate(rays):
    yy = 442 + i * 16
    text(150, yy + 11, f'ray {r}', 10.5, anchor='end', color='#2d3748')
    c = i  # starts one clock after the previous ray
    for (a, b, k) in [(0, 2, 'ctl'), (2, 4, 'mem'), (4, 11, 'math'), (11, 14, 'cmp'), (14, 15, 'ctl'), (15, 16, 'wait')]:
        bar(BX, BS, yy, c + a, c + b, 12, k)
    for (a, b, k) in [(16, 18, 'ctl'), (18, 20, 'mem'), (20, 27, 'math'), (27, 30, 'cmp'), (30, 31, 'ctl'), (31, 32, 'wait')]:
        if c + a < 32:
            bar(BX, BS, yy, c + a, min(c + b, 32), 12, k)
xline = BX + BS * 10.5
add(f'<line x1="{xline}" y1="436" x2="{xline}" y2="574" stroke="#e53e3e" stroke-width="1.5" stroke-dasharray="4 3"/>')
text(xline + 6, 584, 'at clock 10, rays A–H are in 8 different stages of the same pipeline', 11, color='#c53030')
text(BX + BS * 32 + 8, 452, 'each ray', 11, color='#2d3748')
text(BX + BS * 32 + 8, 466, 'starts its', 11, color='#2d3748')
text(BX + BS * 32 + 8, 480, 'next step', 11, color='#2d3748')
text(BX + BS * 32 + 8, 494, '16 clocks', 11, color='#2d3748')
text(BX + BS * 32 + 8, 508, 'later', 11, color='#2d3748')

# ---------------------------------------------------------------- panel C: rt_shade
add('<rect x="12" y="600" width="1176" height="498" rx="10" fill="none" stroke="#cbd5e0" stroke-width="1.2"/>')
text(26, 624, 'C. rt_shade: one shading job (a new job can enter every clock; up to 94 jobs in flight)', 15, 700)
text(26, 642, 'Rows run in parallel. Arrows show which result a later stage needs. Clock 0 = the job enters; the result is ready at clock 94.', 11.5, color='#4a5568')
CX, CS = 250, 9.6
ruler(CX, CS, 672, 94, 10)
rows = [
    ('hit triangle, material', [(0, 4, 'mem', 'read')]),
    ('random numbers', [(0, 8, 'rng', '3 hashes')]),
    ('random light', [(8, 12, 'math', 'pick'), (12, 15, 'mem', 'read')]),
    ('hit point', [(0, 5, 'math', 'o+t·d')]),
    ('color, throughput', [(4, 9, 'math', '×em, ×df')]),
    ('shading normal', [(4, 11, 'math', 'weights'), (11, 41, 'recip', 'normalize  (rsqrt)')]),
    ('face normal', [(3, 11, 'math', 'E1×E2'), (11, 41, 'recip', 'normalize  (rsqrt)')]),
    ('new origin', [(41, 46, 'math', '+ offset')]),
    ('shadow ray', [(46, 47, 'math', ''), (47, 77, 'recip', 'direction + length to light'), (77, 82, 'math', 'cos'), (82, 92, 'math', 'light × cos')]),
    ('reflected direction', [(41, 51, 'math', 'd − 2(d·n)n')]),
    ('jitter next ray', [(51, 93, 'recip', 'cone sample + rotation  (rt_perturb, 42 clocks)')]),
    ('result to scheduler', [(93, 94, 'out', '')]),
]
row_y = {}
for i, (name, bars) in enumerate(rows):
    yy = 684 + i * 31
    row_y[name] = yy
    text(240, yy + 15, name, 11.5, anchor='end', color='#1a202c')
    for (a, b, k, lab) in bars:
        bar(CX, CS, yy, a, b, 20, k, lab if lab else None, small=True)

def cx(c): return CX + CS * c
def dep(r1, c1, r2, c2):
    y1 = row_y[r1] + 20
    y2 = row_y[r2]
    if y2 > y1:
        arrow(f'M{cx(c1):.1f} {y1} V{y2 - 2}', '#c05621')
    else:
        arrow(f'M{cx(c1):.1f} {row_y[r1]} V{y2 + 22}', '#c05621')
dep('face normal', 41, 'new origin', 41)
dep('new origin', 46, 'shadow ray', 46)
dep('reflected direction', 51, 'jitter next ray', 51)
dep('jitter next ray', 93, 'result to scheduler', 93)
text(26, 1064, 'Other inputs: the reflection and the cosine use the shading normal; the new origin uses the hit point; the shadow ray aims at the random light.', 11, color='#c05621')
text(26, 1082, 'Primary rays (camera rays) use the same job slots: the weighted sum builds the camera direction, the "shading normal" stages normalize it, and "jitter" applies the 0.001 rad cone.', 11, color='#4a5568')

add('</svg>')
open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'pipelines.svg'), 'w', encoding='utf-8').write('\n'.join(out))
print('written')
