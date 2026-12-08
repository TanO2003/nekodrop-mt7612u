// SPDX-License-Identifier: GPL-2.0-only
using System.Diagnostics;

namespace NekoDrop.Service;

public sealed partial class Supervisor
{
    EventWaitHandle? _usbRadioStop;
#if NEKODROP_MT7612U
    internal bool UsesUsbOnly => true;
#else
    internal bool UsesUsbOnly => _cfg.Mt76x2uUsb;
#endif

    bool LaunchMt76x2uUsbLocked(int channel, int epoch, int gen)
    {
        try
        {
            Process radio;
            lock (_lock)
            {
                if (!_wanted || epoch != _wifiEpoch || gen != _launchGen) return false;
                // The USB radio has no Wi-Fi station, so it fixes on one channel;
                // ignore peer-channel following and the station-only options.
                channel = _cfg.Mt76x2uChannel is 6 or 44 or 149 ? _cfg.Mt76x2uChannel : 6;
                _channel = channel;
                _startedAt = DateTime.UtcNow;
                _rxAwdl = 0;
                _windowsOwnsStation = false;
                _runningStation = null;
                _cardLabel = "MediaTek MT7612U (USB)";
                _awdlHe80 = false; // fixed 20 MHz; no HE80.
                var exe = Path.Combine(_root, "radio", "nekodrop-radio-mt76x2u.exe");
                _usbRadioStop ??= new EventWaitHandle(false, EventResetMode.ManualReset, @"Local\NekoMt76x2uRadioStop");
                _usbRadioStop.Reset();
                radio = _radio = Spawn(exe, [channel.ToString()], line => OnRadioLine(line, gen), psi =>
                {
                    psi.Environment["DEVOURER_MT7612U_FW_DIR"] = Path.Combine(_root, "radio", "firmware");
                    psi.Environment["NEKO_PARENT_PID"] = Environment.ProcessId.ToString();
                });
            }
            void RadioExited(object? sender, EventArgs args) { lock (_lock) Monitor.PulseAll(_lock); }
            radio.Exited += RadioExited;
            try
            {
                radio.EnableRaisingEvents = true;
                var wait = Stopwatch.StartNew();
                lock (_lock)
                    // The MT7612U firmware bring-up is slow (cold init was ~40-120 s
                    // upstream); allow longer than the 10 s PCI path.
                    while (_wanted && gen == _launchGen && State == RadioState.Starting && !radio.HasExited)
                    {
                        var left = TimeSpan.FromSeconds(150) - wait.Elapsed;
                        if (left <= TimeSpan.Zero) break;
                        Monitor.Wait(_lock, left);
                    }
            }
            finally { radio.Exited -= RadioExited; }
            if (!_wanted || gen != Volatile.Read(ref _launchGen)) return false;
            if (radio.HasExited)
                throw new InvalidOperationException("the MT7612U USB radio exited during bring-up: " + _detail);
            if (State != RadioState.On)
                throw new TimeoutException("the MT7612U USB radio did not report ready; no PCI fallback");
            StartAwdld(channel);
            return true;
        }
        catch (Exception e)
        {
            if (gen != Volatile.Read(ref _launchGen)) return false;
            Say("MT7612U USB start failed: " + e.Message);
            lock (_lock)
            {
                State = _wanted ? RadioState.Error : RadioState.Off;
                _detail = e.Message;
            }
            Publish();
            return false;
        }
    }

    bool StopUsbDaemons()
    {
        // Closing the radio pipe lets awdld free its Wintun interface normally.
        _usbRadioStop?.Set();
        if (_radio is not null && !_radio.WaitForExit(15000))
        {
            Say("USB radio did not stop cleanly; the stop request remains set");
            return false;
        }
        if (_awdld is not null && !_awdld.WaitForExit(10000))
        {
            Say("USB awdld did not exit after the radio stopped");
            return false;
        }
        bool clean = (_radio?.ExitCode ?? 0) == 0 && (_awdld?.ExitCode ?? 0) == 0;
        _awdld = _radio = null;
        return clean;
    }

}
