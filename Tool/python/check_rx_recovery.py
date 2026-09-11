"""Run targeted real-RTL AGC/Gardner regression with Vivado 2020.2.

Requires numpy/scipy. Generated vectors, snapshots and logs stay in artifacts.
The timing scoreboard checks symbol identity, count, continuous lock and wrap,
not merely whether a lock bit was asserted. No DDS/FIR behavioral stubs are used.
"""
from pathlib import Path
import argparse
import subprocess
import numpy as np
from scipy.signal import lfilter
from scipy.interpolate import CubicSpline

ROOT = Path(__file__).resolve().parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--vivado-bin', type=Path, default=Path('D:/Program_Files/Xilinx/Vivado/2020.2/bin'))
    parser.add_argument('--quick', action='store_true')
    args = parser.parse_args()
    work = ROOT / 'artifacts/rx_recovery_regression'
    work.mkdir(parents=True, exist_ok=True)

    def run(tool, *arguments, log):
        result = subprocess.run([str(args.vivado_bin / (tool + '.bat')), *map(str, arguments)],
                                cwd=work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        (work / log).write_text(result.stdout)
        if result.returncode or '[FAIL]' in result.stdout or 'ERROR:' in result.stdout:
            raise RuntimeError(result.stdout[-6000:])
        return result.stdout

    run('xvlog', ROOT/'RTL/modem/rx_farrow_interp.v', ROOT/'RTL/modem/rx_timing_gardner.v',
        ROOT/'RTL/modem/rx_agc.v', ROOT/'Sim/tb_rx_timing_gardner.v', ROOT/'Sim/tb_rx_agc.v', log='compile.log')
    for top in ('tb_rx_agc', 'tb_rx_timing_gardner'):
        run('xelab', top, '-s', top, '--timescale', '1ns/1ps', log=top+'_elab.log')
    agc_log = run('xsim', 'tb_rx_agc', '-runall', log='agc.log')
    assert '[PASS]' in agc_log
    print('[PASS] AGC', flush=True)

    coe = (ROOT/'IP/coeff/rx_rrc_beta050_5sps.coe').read_text().split('coefdata=')[1]
    h = np.array([int(v) for v in coe.strip().rstrip(';').split(',')])/131072
    rng = np.random.default_rng(1234)
    reference = rng.choice([-1, 1], 33000) + 1j*rng.choice([-1, 1], 33000)
    impulses = np.zeros(len(reference)*5, complex)
    impulses[::5] = reference
    matched = lfilter(h, [1], lfilter(h, [1], impulses))
    interpolator = CubicSpline(np.arange(len(matched)), matched)
    cases = [(0, 0., 12000), (-100, 1.3, 12000), (100, 3.7, 12000),
             (0, 2.4, 6000), (0, 4.6, 18000)]
    if args.quick:
        cases = cases[:1]
    for ppm, offset, amplitude in cases:
        name = f'timing_{ppm}_{offset}_{amplitude}'
        positions = np.arange(160000)*(1 + ppm*1e-6) + offset
        samples = interpolator(positions)*amplitude
        np.savetxt(work/'timing_input.txt', np.rint(np.column_stack((samples.real, samples.imag))).astype(int), fmt='%d')
        symbols = (reference.real < 0).astype(int) + 2*(reference.imag < 0).astype(int)
        with (work/'timing_reference.txt').open('w') as stream:
            stream.write(f'{len(symbols)} {round(len(positions)*(1+ppm*1e-6)/5)}\n')
            np.savetxt(stream, symbols, fmt='%d')
        run('xsim', 'tb_rx_timing_gardner', '-runall', log=name+'.log')
        output = np.loadtxt(work/'timing_output.txt', dtype=int)
        decoded = np.where(output[:,0] < 0, -1, 1) + 1j*np.where(output[:,1] < 0, -1, 1)
        # Acq is permitted to settle for 10000 symbols. The remaining >20000
        # outputs must align with ONE fixed reference offset: no hidden slips.
        start = 10000
        best = min((np.count_nonzero(decoded[start:] != reference[start+lag:len(decoded)+lag]), lag)
                   for lag in range(-16, 17))
        unlocked = np.count_nonzero(output[start:,2] != 1)
        expected = len(positions)*(1 + ppm*1e-6)/5
        print(f'{name}: outputs={len(output)} errors={best[0]} lag={best[1]} unlocked={unlocked}', flush=True)
        assert abs(len(output)-expected) < 5, 'symbol count/slip'
        assert best[0] == 0, 'payload symbol mismatch'
        assert unlocked == 0, 'timing lock dropped'
        assert len(output)-start >= 20000, 'insufficient long-run coverage'
        print('[PASS] '+name, flush=True)


if __name__ == '__main__':
    main()
