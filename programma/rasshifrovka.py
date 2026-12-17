"""Расшифровка записи: звук → текст, где видно, кто говорит. Работает на этом Mac, без интернета.

    python3 rasshifrovka.py --model папка_модели --lang ru запись.m4a текст.txt

Рядом с записью лежит <имя>.json от «Записи встреч»: левый канал - микрофон, правый - звук звонка,
имена, отметки. Без него запись расшифруется сплошным текстом, без подписей.
"""

import argparse
import bisect
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import wave

PARA_GAP_SEC = 2.0      # пауза, после которой начинается новый абзац
PARA_MAX_SEC = 90       # максимум длины абзаца, потом принудительный разрыв
FRAME_SEC = 0.02        # окно громкости для разметки, 20 мс
TURN_GAP_SEC = 5.0      # пауза, после которой реплика того же человека начинается заново
MIN_SYSTEM_SHARE = 0.03 # на звук звонка меньше 3% слов - встреча вживую, разметку не ставим
MIN_SYSTEM_TURNS = 3    # и хотя бы 3 ответа собеседника (ролик, включённый на живой встрече, - не звонок)
VOICE_FLOOR = 3e-4      # громкость ниже -70 дБ - цифровая тишина
VOICE_OVER_NOISE = 3.0  # голос - окно громче шума канала хотя бы в 3 раза (~10 дБ)
SILENCE_SEC = 3.0       # тишину длиннее вырезаем до распознавания
SILENCE_EDGE_SEC = 0.5  # столько тишины оставляем с каждой стороны речи
SOUND_OVER_NOISE = 2.0  # для вырезания порог ниже, чем для подписей: тихая речь должна остаться
PIECE_SEC = 28          # распознаём кусками: whisper слушает по 30 секунд
PIECE_MIN_SEC = 15      # раньше этого места сплошную речь не режем
# Фразы из титров, на которых whisper учился: на шуме выдаёт их вместо речи. Убираем, только если фраза такая целиком.
INVENTED = re.compile(r"\W*(продолжение следует|спасибо за просмотр|(редактор )?субтитр\w* (сделал|создавал|делал|подогнал|а\.).*)\W*", re.I)
MONTHS = ["января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября", "октября",
          "ноября", "декабря"]


def decode_audio(path, keep_channels=False):
    """Декодирует любой аудиофайл в float32 16kHz через afconvert (часть macOS).

    По умолчанию сводит в моно; keep_channels=True - массив (кадры, каналы)."""
    import numpy as np
    tmp_dir = tempfile.mkdtemp(prefix="whisper_")
    wav_path = os.path.join(tmp_dir, "audio.wav")
    r = subprocess.run(
        ["afconvert", "-f", "WAVE", "-d", "LEI16@16000", path, wav_path],
        capture_output=True, text=True)
    if r.returncode != 0 or not os.path.exists(wav_path):
        shutil.rmtree(tmp_dir, ignore_errors=True)
        raise RuntimeError(f"не получилось прочитать запись: {r.stderr.strip()}")
    try:
        with wave.open(wav_path, "rb") as w:
            n_ch = w.getnchannels()
            frames = w.readframes(w.getnframes())
        audio = np.frombuffer(frames, dtype=np.int16).astype(np.float32) / 32768.0
        if n_ch > 1:
            audio = audio.reshape(-1, n_ch)
            if not keep_channels:
                audio = audio.mean(axis=1)
        return audio
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def load_meta(path):
    """Описание каналов от «Записи встреч»: <имя>.json рядом с аудио. Нет или чужое - None."""
    p = os.path.splitext(path)[0] + ".json"
    if not os.path.exists(p):
        return None
    try:
        with open(p, encoding="utf-8") as f:
            meta = json.load(f)
    except (OSError, ValueError):
        return None
    ch = meta.get("channels") if isinstance(meta, dict) else None
    if not isinstance(ch, dict) or ch.get("left") != "mic" or ch.get("right") != "system":
        return None
    return meta


# ---------- два канала: кто говорит ----------

def frame_rms(x):
    import numpy as np
    win = int(16000 * FRAME_SEC)
    n = len(x) // win
    if n == 0:
        return np.zeros(0, dtype=np.float32)
    return np.sqrt((x[:n * win].reshape(n, win) ** 2).mean(axis=1))


def channel_stats(rms):
    """(громкость речи, порог голоса) канала. Шум - 20-й перцентиль окон (паузы, гул комнаты),
    голос - окна громче шума в VOICE_OVER_NOISE раз. Громкость 0 - голоса в канале нет:
    меньше секунды за всю запись (микрофон молчал, звонка не было)."""
    import numpy as np
    if len(rms) == 0:
        return 0.0, VOICE_FLOOR * VOICE_OVER_NOISE
    threshold = max(float(np.percentile(rms, 20)), VOICE_FLOOR) * VOICE_OVER_NOISE
    voiced = rms[rms > threshold]
    if len(voiced) < 1.0 / FRAME_SEC:
        return 0.0, threshold
    return float(np.percentile(voiced, 95)), threshold


def mix_channels(mic, system):
    """Сводит каналы в моно для whisper с выравниванием громкости: тихий микрофон не тонет в звонке.
    Канал без голоса не усиливаем - иначе whisper получит раздутый шум."""
    import numpy as np
    out = np.zeros_like(mic)
    for ch in (mic, system):
        level, _ = channel_stats(frame_rms(ch))
        out += ch * (min(0.2 / level, 30.0) if level > 0 else 1.0)
    return np.clip(out, -1.0, 1.0).astype(np.float32)


def sounding(channels):
    """Окна громкости, где хоть в одном канале что-то слышно."""
    import numpy as np
    sound = None
    for ch in channels:
        rms = frame_rms(ch)
        if len(rms) == 0:
            return np.zeros(0, dtype=bool)
        loud = rms > max(float(np.percentile(rms, 20)), VOICE_FLOOR) * SOUND_OVER_NOISE
        sound = loud if sound is None else sound | loud
    return sound


def parts_without_silence(sound, total):
    """Отрезки записи (начало, конец в секундах) без долгой тишины.

    На тишине whisper выдумывает слова («Продолжение следует») и теряет настоящие рядом с ней."""
    import numpy as np
    frames = np.flatnonzero(sound)
    if len(frames) == 0:
        return []
    breaks = np.flatnonzero(np.diff(frames) * FRAME_SEC > SILENCE_SEC)
    first = frames[np.concatenate(([0], breaks + 1))]
    last = frames[np.concatenate((breaks, [len(frames) - 1]))] + 1
    return [(max(0.0, a * FRAME_SEC - SILENCE_EDGE_SEC), min(total, b * FRAME_SEC + SILENCE_EDGE_SEC))
            for a, b in zip(first.tolist(), last.tolist())]


def pieces(audio, parts):
    """Собирает отрезки в куски до PIECE_SEC. Длинный отрезок делит в самом тихом месте.

    Если распознавать запись целиком, whisper иногда сбивается и пропускает минуты речи подряд.
    С кусками сбой остаётся внутри одного куска."""
    import numpy as np
    short = []
    for a, b in parts:
        while b - a > PIECE_SEC:
            rms = frame_rms(audio[int((a + PIECE_MIN_SEC) * 16000):int((a + PIECE_SEC) * 16000)])
            quiet = np.convolve(rms, np.ones(15) / 15, "valid")  # средняя громкость за 0,3 с
            middle = a + PIECE_MIN_SEC + (int(np.argmin(quiet)) + 7) * FRAME_SEC
            short.append((a, middle))
            a = middle
        short.append((a, b))
    out, length = [], 0.0
    for a, b in short:
        if out and length + b - a <= PIECE_SEC:
            out[-1].append((a, b))
            length += b - a
        else:
            out.append([(a, b)])
            length = b - a
    return out


def cut(audio, parts):
    """Склеивает отрезки parts в одну запись."""
    import numpy as np
    return np.concatenate([audio[int(a * 16000):int(b * 16000)] for a, b in parts])


def restore_times(segments, parts):
    """Переводит время слов и фраз из склеенного куска обратно во время записи."""
    starts, total = [], 0.0
    for a, b in parts:
        starts.append(total)
        total += (int(b * 16000) - int(a * 16000)) / 16000

    def move(item):
        # Отрезок выбираем по середине слова: границы на стыке whisper размывает.
        k = max(0, bisect.bisect_right(starts, (item["start"] + item["end"]) / 2) - 1)
        a, b = parts[k]
        for key in ("start", "end"):
            item[key] = min(max(a + float(item[key]) - starts[k], a), b)
    for seg in segments:
        words = seg.get("words") or []
        for w in words:
            move(w)
        if words:
            seg["start"], seg["end"] = words[0]["start"], words[-1]["end"]
        else:
            move(seg)


def recognize_pieces(transcribe, audio, sound):
    """Распознаёт запись кусками. Фразы, под которыми ничего не звучит, выбрасывает: whisper их придумал."""
    segments, language = [], None
    for parts in pieces(audio, parts_without_silence(sound, len(audio) / 16000)):
        # Прошлый текст whisper не показываем: на плохом звуке он начинает повторять сам себя.
        result = transcribe(cut(audio, parts), language=language, condition_on_previous_text=False)
        language = language or result.get("language")
        found = result.get("segments") or []
        restore_times(found, parts)
        for s in found:
            under = sound[max(0, int((s["start"] - 0.2) / FRAME_SEC)):int((s["end"] + 0.2) / FRAME_SEC)]
            if under.sum() * FRAME_SEC >= 0.15 and not INVENTED.fullmatch(s["text"]):
                segments.append(s)
    return {"segments": segments}


def label_words(result, mic, system):
    """Ставит каждому слову speaker: mic / system. На отрезке слова смотрим, в каком канале голос
    (громче шума канала). Голос в обоих (без наушников микрофон слышит колонки) - сравниваем
    громкость, каждый канал нормирован на свою громкость речи.
    Возвращает (доля слов собеседника, сколько раз он отвечал на реплику в микрофон); (None, 0) - голоса
    в звуке звонка нет."""
    rm, rs = frame_rms(mic), frame_rms(system)
    (lm, tm), (ls, ts) = channel_stats(rm), channel_stats(rs)
    words = [w for seg in result.get("segments") or [] for w in seg.get("words") or []]
    n = min(len(rm), len(rs))
    if ls == 0 or not words or n == 0:
        return None, 0
    clear = []  # голос ровно в одном канале - такую подпись сглаживание не трогает
    for w in words:
        i0 = min(int(w.get("start", 0) / FRAME_SEC), n - 1)
        i1 = min(max(i0 + 1, int(math.ceil(w.get("end", 0) / FRAME_SEC))), n)
        em, es = float(rm[i0:i1].mean()), float(rs[i0:i1].mean())
        voice_m, voice_s = lm > 0 and em > tm, es > ts
        if voice_m and voice_s:
            w["speaker"] = "mic" if em / lm >= es / ls else "system"
        elif voice_m or voice_s:
            w["speaker"] = "mic" if voice_m else "system"
        else:
            # Порог не прошёл никто (тихий ответ, шумный микрофон): берём канал, который заметнее
            # поднялся над своим шумом. Совсем тихие слова (whisper поставил их в паузу) - соседям ниже.
            am = em * VOICE_OVER_NOISE / tm if lm > 0 else 0.0
            a_s = es * VOICE_OVER_NOISE / ts
            w["speaker"] = ("mic" if am >= a_s else "system") if max(am, a_s) > 1.5 else None
        clear.append(voice_m != voice_s)
    # Слова без явного голоса (оба канала тихие) - тому же, кто говорил рядом.
    last = None
    for w in words:
        last = w["speaker"] = w["speaker"] or last
    last = None
    for w in reversed(words):
        last = w["speaker"] = w["speaker"] or last
    for w in words:
        w["speaker"] = w["speaker"] or "mic"
    # Вкрапление в 1-2 слова короче секунды посреди реплики другого человека, впритык к ней и без
    # ясного голоса в одном канале - шум, отдаём соседям. Короткий ясный ответ («Да») не трогаем.
    runs = []
    for i, w in enumerate(words):
        if runs and runs[-1][2] == w["speaker"]:
            runs[-1][1] = i + 1
        else:
            runs.append([i, i + 1, w["speaker"]])
    for k in range(1, len(runs) - 1):
        a, b, sp = runs[k]
        if (runs[k - 1][2] == runs[k + 1][2] != sp and b - a <= 2
                and words[b - 1].get("end", 0) - words[a].get("start", 0) < 1.0
                and not any(clear[a:b])
                and words[a].get("start", 0) - words[a - 1].get("end", 0) <= 0.3
                and words[b].get("start", 0) - words[b - 1].get("end", 0) <= 0.3):
            for i in range(a, b):
                words[i]["speaker"] = runs[k - 1][2]
            runs[k][2] = runs[k - 1][2]
    turns, prev = 0, None
    for w in words:
        if w["speaker"] != prev:
            turns += w["speaker"] == "system" and prev == "mic"
            prev = w["speaker"]
    return sum(w["speaker"] == "system" for w in words) / len(words), turns


def recognize(path, model, lang, meta):
    import whisper_mac
    mlx_whisper = whisper_mac.load()
    audio = decode_audio(path, keep_channels=meta is not None)
    channels = None
    if audio.ndim == 2:
        channels = (audio[:, 0].copy(), audio[:, 1].copy())
        audio = mix_channels(*channels)
    print(f"длительность {len(audio) / 16000 / 60:.1f} мин, распознаю", flush=True)
    t0 = time.time()

    def transcribe(piece, language, **options):
        return mlx_whisper.transcribe(piece, path_or_hf_repo=model, language=lang or language, verbose=None,
                                      word_timestamps=channels is not None, **options)
    result = recognize_pieces(transcribe, audio, sounding(channels or (audio,)))
    print(f"распознано за {time.time() - t0:.0f} сек")
    share, turns = label_words(result, *channels) if channels is not None else (None, 0)
    call = share is not None and share >= MIN_SYSTEM_SHARE and (turns >= MIN_SYSTEM_TURNS or share >= 0.2)
    return result, call


# ---------- готовый текст ----------

def fmt_ts(seconds):
    s = int(seconds or 0)
    return f"{s // 3600:02d}:{s % 3600 // 60:02d}:{s % 60:02d}"


def mark_lines(marks, upto):
    """Отметки (⌃⌥M) со временем не позже upto; выданные убирает из списка.
    Отметка встаёт после реплики, во время которой её поставили: реплику не режем, время точное."""
    out = []
    while marks and marks[0] <= upto:
        out += [f"★ Отметка [{fmt_ts(marks.pop(0))}]", ""]
    return out


def header(path, meta, call):
    meta = meta or {}
    labels = meta.get("labels") or {}
    me, they = labels.get("mic") or "Я", labels.get("system") or "Собеседник"
    people = meta.get("participants") or []
    lines = [f"Встреча: {meta.get('title') or os.path.splitext(os.path.basename(path))[0]}"]
    try:
        d = time.strptime(meta["started"][:16], "%Y-%m-%dT%H:%M")
        lines.append(f"Когда: {d.tm_mday} {MONTHS[d.tm_mon - 1]} {d.tm_year}, {d.tm_hour:02d}:{d.tm_min:02d}")
    except (KeyError, TypeError, ValueError):
        pass
    if people:
        lines.append("Участники: " + ", ".join([me, *people]))
    if call:
        lines.append(f"Кто говорит: «{me}» - микрофон, «{they}» - звук звонка"
                     + ("" if len(people) == 1 else ", все участники под одним именем"))
    elif meta:
        lines.append("Подписей нет: голосов из звонка почти не слышно, похоже на встречу вживую")
    return lines + [""], {"mic": me, "system": they}


def render(result, path, meta, call):
    lines, names = header(path, meta, call)
    marks = sorted((meta or {}).get("marks") or [])
    segments = result.get("segments") or []
    if call:
        parts = [(w["speaker"], w["start"], w["end"], w["word"]) for s in segments for w in s.get("words") or []]
        gap = TURN_GAP_SEC
    else:
        parts = [(None, s["start"], s["end"], " " + s["text"].strip()) for s in segments]
        gap = PARA_GAP_SEC
    if not parts:
        lines += ["Речи в записи не слышно.", ""]
    text, start, speaker, prev_end = [], None, None, None

    def flush():
        said = "".join(text).strip()
        if said:
            lines.extend([f"[{fmt_ts(start)}] " + (f"{names[speaker]}: " if speaker else "") + said, ""])
    for who, begin, end, word in parts:
        if not word.strip():
            continue
        if start is None or who != speaker or begin - prev_end > gap or begin - start > PARA_MAX_SEC:
            flush()
            lines.extend(mark_lines(marks, begin))
            text, start, speaker = [], begin, who
        text.append(word)
        prev_end = end
    flush()
    lines.extend(mark_lines(marks, float("inf")))
    return "\n".join(lines)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("audio")
    p.add_argument("text")
    p.add_argument("--model", required=True)
    p.add_argument("--lang", default="")
    a = p.parse_args()
    try:
        meta = load_meta(a.audio)
        result, call = recognize(a.audio, a.model, a.lang, meta)
        with open(a.text + ".part", "w", encoding="utf-8") as f:
            f.write(render(result, a.audio, meta, call))
        os.replace(a.text + ".part", a.text)  # недописанный текст программа не увидит
    except Exception as e:
        sys.exit(f"ОШИБКА: {e}")
    print(f"готово: {a.text}")


if __name__ == "__main__":
    main()
