"""Self-check generated DDS/RRC models against tag/latency and convolution scores.

Generate IP first with scripts/create_rx_dsp_ips.tcl. No behavioral IP stubs,
GUI project, numpy, or scipy required. Logs and vectors stay under artifacts.
"""
import argparse
from pathlib import Path
import random
import subprocess

ROOT = Path(__file__).resolve().parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--vivado-bin', type=Path,
                        default=Path('D:/Program_Files/Xilinx/Vivado/2020.2/bin'))
    args = parser.parse_args()
    work = ROOT / 'artifacts/rx_dsp_ips_regression'
    work.mkdir(parents=True, exist_ok=True)

    def run(tool, *arguments, log):
        result = subprocess.run([str(args.vivado_bin / (tool + '.bat')),
                                 *map(str, arguments)], cwd=work,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        (work / log).write_text(result.stdout)
        if result.returncode or any(token in result.stdout for token in ('[FAIL]', 'ERROR:', 'Error:', 'Fatal:')):
            raise RuntimeError(result.stdout[-6000:])
        return result.stdout

    coe = (ROOT / 'IP/coeff/rx_rrc_beta050_5sps.coe').read_text().split('coefdata=')[1]
    coeff = [int(x) for x in coe.strip().rstrip(';').split(',')]
    rng = random.Random(731)
    samples = [(65536, -32768)] + [(0, 0)] * 49
    samples += [(rng.randint(-20000, 20000), rng.randint(-20000, 20000)) for _ in range(100)]
    samples += [(0, 0)] * 50

    def rounded(value):
        magnitude = (abs(value) + 65536) >> 17
        return max(-524288, min(524287, -magnitude if value < 0 else magnitude))

    with (work / 'rrc_vectors.txt').open('w') as output:
        for n, (i, q) in enumerate(samples):
            expected = [rounded(sum(coeff[k] * samples[n-k][axis]
                                    for k in range(min(n+1, len(coeff))))) for axis in (0, 1)]
            output.write(f'{i} {q} {expected[0]} {expected[1]} {9 if n < 100 else rng.randint(9, 19)}\n')

    for name in ('qpsk_rx_dds', 'qpsk_rx_rrc_fir'):
        ip = ROOT / 'IP/generated' / name
        run('xvhdl', ip / 'sim' / (name + '.vhd'), log=name + '_compile.log')
        mif = ip / (name + '.mif')
        if mif.exists():
            (work / mif.name).write_bytes(mif.read_bytes())
    run('xvlog', ROOT / 'RTL/modem/rx_dds_wrapper.v', ROOT / 'RTL/modem/rx_rrc_filter.v',
        ROOT / 'Sim/tb_rx_dsp_ips.v', log='compile.log')
    run('xelab', 'tb_rx_dsp_ips', '-s', 'tb_rx_dsp_ips', '-L', 'dds_compiler_v6_0_20',
        '-L', 'fir_compiler_v7_2_15', '--timescale', '1ns/1ps', log='elaborate.log')
    result = run('xsim', 'tb_rx_dsp_ips', '-runall', log='simulation.log')
    if '[PASS]' not in result:
        raise RuntimeError('Simulation ended without PASS')
    print(next(line for line in result.splitlines() if '[PASS]' in line))


if __name__ == '__main__':
    main()
