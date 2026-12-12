# Rustlift stems engine (T32). usage: stems.py MODE IN.wav OUTDIR [strength 1-100]
# MODE: voice | minus | drums (run by the "sep" python) · denoise (run by the "cv" python).
# Writes OUTDIR/<name>.wav; prints "P 0.42" progress estimates.
import glob, os, sys, threading, time
import numpy as np, soundfile as sf

mode, src, out = sys.argv[1], sys.argv[2], sys.argv[3]
L = os.path.expanduser("~/.local/share/rustlift-stems")
seconds = sf.info(src).duration
# measured on this Mac (M4 Pro): seconds of work per second of sound, plus model loading
expect = 6 + seconds * {"voice": 0.25, "minus": 0.35, "drums": 0.35, "denoise": 0.1}[mode]

def ticker():
    t = time.time()
    while True:
        time.sleep(1)
        print(f"P {min(0.95, (time.time() - t) / expect):.2f}", flush=True)

threading.Thread(target=ticker, daemon=True).start()

def write(name, data, rate):
    peak = float(np.abs(data).max() or 0)
    sf.write(f"{out}/{name}.wav", data / peak if peak > 1 else data, rate, subtype="PCM_24")

if mode == "denoise":
    os.chdir(L)  # ClearerVoice keeps its model in ./checkpoints
    from clearvoice import ClearVoice
    model = ClearVoice(task="speech_enhancement", model_names=["MossFormer2_SE_48K"])
    clean = model(input_path=src, online_write=False)
    model.write(clean, output_path=f"{out}/raw.wav")
    a, rate = sf.read(f"{out}/raw.wav", always_2d=True)
    k = float(sys.argv[4]) / 100 if len(sys.argv) > 4 else 1.0
    if k < 1:  # keep some of the original under the cleaned voice
        b, _ = sf.read(src, always_2d=True)
        n = min(len(a), len(b))
        b = b[:n] if a.shape[1] == b.shape[1] else b[:n].mean(axis=1, keepdims=True)
        a = a[:n] * k + b * (1 - k)
    write("denoised", a, rate)
else:
    from audio_separator.separator import Separator
    work = f"{out}/parts"
    sep = Separator(output_dir=work, model_file_dir=f"{L}/models", log_level=40, normalization_threshold=1.0)
    sep.load_model(model_filename="vocals_mel_band_roformer.ckpt" if mode == "voice" else "htdemucs_ft.yaml")
    sep.separate(src)
    parts, rate = {}, 44100
    for f in glob.glob(f"{work}/*.wav"):
        name = f.rsplit("_(", 1)[1].split(")")[0].lower()
        parts[name], rate = sf.read(f, always_2d=True)
    def total(skip):
        return sum(v for k, v in parts.items() if k != skip)
    if mode == "voice":
        write("voice", parts["vocals"], rate)
    elif mode == "minus":
        write("minus", total("vocals"), rate)
    else:
        write("drums", parts["drums"], rate)
        write("nodrums", total("drums"), rate)
