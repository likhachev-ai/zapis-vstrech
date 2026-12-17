"""Запуск mlx-whisper без тяжёлых спутников.

Ему нужны numba, scipy и huggingface_hub - больше 250 МБ ради трёх мест. Здесь эти места закрыты своим кодом:
- numba ускоряет расстановку слов по времени. Тот же расчёт ниже написан на списках Python, это доли секунды на отрывок;
- scipy даёт один медианный фильтр - он есть в numpy;
- huggingface_hub скачивает модель. Её скачивает сама программа, сюда приходит готовая папка.
"""

import sys
import types

import numpy as np


def medfilt(x, kernel_size):
    """scipy.signal.medfilt для окна по последней оси. Края не нужны: whisper их отрезает."""
    width = kernel_size[-1]
    windows = np.lib.stride_tricks.sliding_window_view(x, width, axis=-1)
    middle = np.partition(windows, width // 2, axis=-1)[..., width // 2]
    return np.pad(middle, [(0, 0)] * (x.ndim - 1) + [(width // 2, width // 2)])


def dtw(x):
    """Самый дешёвый путь по таблице «слово - момент времени». Повторяет dtw_cpu из mlx_whisper.timing."""
    n, m = x.shape
    inf = float("inf")
    above = [0.0] + [inf] * m
    steps = []
    for values in x.tolist():
        left, row, trace = inf, [inf], bytearray(m + 1)
        for j in range(m):
            diagonal, up = above[j], above[j + 1]
            if diagonal < up and diagonal < left:
                best, step = diagonal, 0
            elif up < diagonal and up < left:
                best, step = up, 1
            else:
                best, step = left, 2
            left = values[j] + best
            row.append(left)
            trace[j + 1] = step
        above = row
        steps.append(trace)
    i, j, path = n, m, []
    while i > 0 or j > 0:
        path.append((i - 1, j - 1))
        step = 2 if i == 0 else 1 if j == 0 else steps[i - 1][j]
        i -= step != 2
        j -= step != 1
    return np.array(path)[::-1].T


def load():
    """Готовый к работе модуль mlx_whisper."""
    numba = types.ModuleType("numba")
    numba.jit = lambda *_, **__: lambda f: f
    scipy = types.ModuleType("scipy")
    scipy.signal = types.SimpleNamespace(medfilt=medfilt)
    hub = types.ModuleType("huggingface_hub")
    hub.snapshot_download = None
    sys.modules.update(numba=numba, scipy=scipy, huggingface_hub=hub)
    import mlx_whisper
    import mlx_whisper.timing
    mlx_whisper.timing.dtw = dtw
    return mlx_whisper
