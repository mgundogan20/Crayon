Frozen 80x45 scene used for the board reset test (sha256 of scene.bin: 25b045e1bda545fb...).
scene.bin's render command says 34 samples; the board test overrode it to 1 bounce, no shadows,
1 sample (render payload bytes 56/57 = 1/0, bytes 62-63 = 1).
Board, after BTNC + load, 5 renders, identical across two resets:
  render 0: 52404 cycles, frame CRC32 68829a13
  render 1: 53924 cycles, frame CRC32 ad880040
  render 2: 53425 cycles, frame CRC32 d6d53167
  render 3: 52566 cycles, frame CRC32 20d8628e
  render 4: 52729 cycles, frame CRC32 451a9322
CRC32 is over the raw READ_FRAME bytes (R,G,B per pixel, pixel index y*width+x).
reference_rgb.hex is FakePGA for the export's own settings (34 samples), not the 1-sample test.
