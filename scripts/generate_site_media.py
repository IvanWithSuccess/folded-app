#!/usr/bin/env python3
"""
Generates clean, retina macOS UI screenshots (with numbered callout pins and zero personal data)
and a smooth 1080p Apple-Keynote-style H.264 MP4 video presentation for the Folded Cloud website.
"""

import math
import os
import subprocess
import tempfile
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent
LOGO_PATH = ROOT / "docs" / "assets" / "logo.png"
OUT_DIR = ROOT / "website" / "assets"
SHOTS_DIR = OUT_DIR / "screenshots"
SHOTS_DIR.mkdir(parents=True, exist_ok=True)

FONT_HELVETICA_PATH = "/System/Library/Fonts/HelveticaNeue.ttc"
FONT_MONO_PATH = "/System/Library/Fonts/SFNSMono.ttf"
FONT_FALLBACK_PATH = "/Library/Fonts/Arial Unicode.ttf"


def load_font(size: int, weight: str = "regular") -> ImageFont.FreeTypeFont:
    if weight == "mono" and os.path.exists(FONT_MONO_PATH):
        return ImageFont.truetype(FONT_MONO_PATH, size)
    if os.path.exists(FONT_HELVETICA_PATH):
        # HelveticaNeue.ttc indices on macOS: 0=Regular, 1=Bold, 10=Medium
        idx = 1 if weight in ("bold", "semibold") else (10 if weight == "medium" else 0)
        try:
            return ImageFont.truetype(FONT_HELVETICA_PATH, size, index=idx)
        except Exception:
            return ImageFont.truetype(FONT_HELVETICA_PATH, size, index=0)
    return ImageFont.truetype(FONT_FALLBACK_PATH, size)


def text_w(draw: ImageDraw.ImageDraw, text: str, font: ImageFont.FreeTypeFont) -> int:
    bb = draw.textbbox((0, 0), text, font=font)
    return int(bb[2] - bb[0])


def measure_button_w(draw: ImageDraw.ImageDraw, text: str, pad_x: int = 14) -> int:
    return text_w(draw, text, load_font(13, "medium")) + pad_x * 2


def draw_button_right(draw: ImageDraw.ImageDraw, right_x: int, y: int, text: str, style: str = "secondary", h: int = 32, pad_x: int = 14) -> tuple[int, int, int, int]:
    w = measure_button_w(draw, text, pad_x=pad_x)
    return draw_button(draw, right_x - w, y, text, style=style, h=h, pad_x=pad_x)


def load_logo(size: int, radius: int = 10) -> Image.Image:
    logo = Image.open(LOGO_PATH).convert("RGBA").resize((size, size), Image.Resampling.LANCZOS)
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, size, size), radius=radius, fill=255)
    out = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    out.paste(logo, (0, 0), mask)
    return out


# Palette (Light macOS Sequoia / Apple HIG)
BG_CANVAS = (242, 244, 248, 255)
WIN_BG = (246, 246, 248, 255)
CARD_BG = (255, 255, 255, 255)
SIDEBAR_BG = (237, 239, 243, 255)
BORDER = (224, 227, 233, 255)
DIVIDER = (232, 234, 238, 255)
TEXT_PRIMARY = (26, 28, 32, 255)
TEXT_SECONDARY = (110, 116, 128, 255)
TEXT_TERTIARY = (148, 154, 166, 255)
ACCENT = (10, 132, 255, 255)
ACCENT_SOFT = (232, 243, 255, 255)
GREEN = (48, 209, 88, 255)
ORANGE = (255, 149, 0, 255)
RED = (255, 59, 48, 255)
INDIGO = (88, 86, 214, 255)
TEAL = (48, 176, 199, 255)
PURPLE = (175, 82, 222, 255)
GRAY_BTN = (236, 238, 242, 255)


def make_canvas(w: int, h: int, bg_top=(238, 242, 249), bg_bot=(226, 233, 244)) -> Image.Image:
    img = Image.new("RGBA", (w, h))
    draw = ImageDraw.Draw(img)
    for y in range(h):
        t = y / max(1, h - 1)
        c = tuple(int(bg_top[i] * (1 - t) + bg_bot[i] * t) for i in range(3)) + (255,)
        draw.line([(0, y), (w, y)], fill=c)
    return img


def draw_mac_window(canvas: Image.Image, box: tuple[int, int, int, int], title: str = "Folded Cloud", radius: int = 18):
    x0, y0, x1, y1 = box
    w, h = x1 - x0, y1 - y0
    # Soft drop shadow
    shadow = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle((x0, y0 + 10, x1, y1 + 14), radius=radius, fill=(20, 30, 50, 44))
    shadow = shadow.filter(ImageFilter.GaussianBlur(22))
    canvas.alpha_composite(shadow)

    draw = ImageDraw.Draw(canvas)
    draw.rounded_rectangle(box, radius=radius, fill=WIN_BG, outline=(205, 210, 220, 255), width=1)

    # Traffic lights
    cy = y0 + 22
    for idx, col in enumerate([(255, 95, 86, 255), (255, 189, 46, 255), (39, 201, 63, 255)]):
        cx = x0 + 22 + idx * 22
        draw.ellipse((cx - 6, cy - 6, cx + 6, cy + 6), fill=col)

    if title:
        f = load_font(14, "semibold")
        draw.text((x0 + 86, y0 + 13), title, font=f, fill=TEXT_SECONDARY)
    return draw


def draw_button(draw: ImageDraw.ImageDraw, x: int, y: int, text: str, style: str = "secondary", h: int = 32, pad_x: int = 14) -> tuple[int, int, int, int]:
    f = load_font(13, "medium")
    bbox = draw.textbbox((0, 0), text, font=f)
    tw = bbox[2] - bbox[0]
    w = tw + pad_x * 2
    bg = ACCENT if style == "primary" else (RED if style == "danger" else GRAY_BTN)
    fg = (255, 255, 255, 255) if style in ("primary", "danger") else TEXT_PRIMARY
    outline = None if style in ("primary", "danger") else (215, 218, 226, 255)
    draw.rounded_rectangle((x, y, x + w, y + h), radius=8, fill=bg, outline=outline, width=1)
    draw.text((x + pad_x, y + (h - (bbox[3] - bbox[1])) // 2 - 2), text, font=f, fill=fg)
    return (x, y, x + w, y + h)


def draw_switch(draw: ImageDraw.ImageDraw, x: int, y: int, on: bool = True):
    w, h = 44, 24
    bg = ACCENT if on else (208, 212, 220, 255)
    draw.rounded_rectangle((x, y, x + w, y + h), radius=12, fill=bg)
    kx = x + w - 21 if on else x + 3
    draw.ellipse((kx, y + 3, kx + 18, y + 21), fill=(255, 255, 255, 255))


def draw_badge(draw: ImageDraw.ImageDraw, x: int, y: int, text: str, bg=ACCENT_SOFT, fg=ACCENT):
    f = load_font(12, "medium")
    bbox = draw.textbbox((0, 0), text, font=f)
    tw = bbox[2] - bbox[0]
    w, h = tw + 16, 24
    draw.rounded_rectangle((x, y, x + w, y + h), radius=12, fill=bg)
    draw.text((x + 8, y + 4), text, font=f, fill=fg)
    return w


def draw_icon_tile(draw: ImageDraw.ImageDraw, x: int, y: int, color: tuple, glyph: str, size: int = 34):
    draw.rounded_rectangle((x, y, x + size, y + size), radius=8, fill=color)
    w = (255, 255, 255, 255)
    cx, cy = x + size // 2, y + size // 2
    if glyph == "sync":
        r = size // 4
        draw.arc((cx - r, cy - r, cx + r, cy + r), start=40, end=320, fill=w, width=2)
        draw.polygon([(cx + r + 1, cy - 5), (cx + r + 1, cy + 2), (cx + r - 6, cy - 1)], fill=w)
    elif glyph == "power":
        r = size // 4
        draw.arc((cx - r, cy - r + 1, cx + r, cy + r + 1), start=300, end=240, fill=w, width=2)
        draw.line([(cx, cy - r - 2), (cx, cy + 1)], fill=w, width=2)
    elif glyph == "download":
        draw.line([(cx, cy - 7), (cx, cy + 5)], fill=w, width=2)
        draw.line([(cx - 5, cy + 1), (cx, cy + 6), (cx + 5, cy + 1)], fill=w, width=2)
        draw.line([(cx - 6, cy + 8), (cx + 6, cy + 8)], fill=w, width=2)
    elif glyph == "auto":
        draw.polygon([(cx, cy - 8), (cx + 3, cy - 3), (cx + 8, cy), (cx + 3, cy + 3), (cx, cy + 8), (cx - 3, cy + 3), (cx - 8, cy), (cx - 3, cy - 3)], fill=w)
    elif glyph == "mirror":
        draw.line([(cx - 9, cy - 4), (cx + 9, cy - 4)], fill=w, width=2)
        draw.line([(cx + 4, cy - 8), (cx + 9, cy - 4), (cx + 4, cy)], fill=w, width=2)
        draw.line([(cx - 9, cy + 4), (cx + 9, cy + 4)], fill=w, width=2)
        draw.line([(cx - 4, cy), (cx - 9, cy + 4), (cx - 4, cy + 8)], fill=w, width=2)
    elif glyph == "lock":
        draw.arc((cx - 5, cy - 9, cx + 5, cy + 1), start=180, end=360, fill=w, width=2)
        draw.rounded_rectangle((cx - 7, cy - 2, cx + 7, cy + 8), radius=2, fill=w)
    elif glyph == "threads":
        draw.line([(cx - 4, cy - 7), (cx - 4, cy + 7)], fill=w, width=2)
        draw.line([(cx - 8, cy - 3), (cx - 4, cy - 7), (cx, cy - 3)], fill=w, width=2)
        draw.line([(cx + 4, cy - 7), (cx + 4, cy + 7)], fill=w, width=2)
        draw.line([(cx, cy + 3), (cx + 4, cy + 7), (cx + 8, cy + 3)], fill=w, width=2)
    elif glyph == "chunks":
        draw.rectangle((cx - 7, cy - 7, cx - 1, cy - 1), fill=w)
        draw.rectangle((cx + 1, cy - 7, cx + 7, cy - 1), fill=w)
        draw.rectangle((cx - 7, cy + 1, cx - 1, cy + 7), fill=w)
        draw.rectangle((cx + 1, cy + 1, cx + 7, cy + 7), fill=w)
    else:
        f = load_font(16, "bold")
        bbox = draw.textbbox((0, 0), glyph, font=f)
        tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
        draw.text((x + (size - tw) // 2, y + (size - th) // 2 - 2), glyph, font=f, fill=w)


def draw_pin(draw: ImageDraw.ImageDraw, cx: int, cy: int, num: int):
    r = 15
    draw.ellipse((cx - r - 2, cy - r - 2, cx + r + 2, cy + r + 2), fill=(255, 255, 255, 255))
    draw.ellipse((cx - r, cy - r, cx + r, cy + r), fill=(10, 112, 245, 255))
    f = load_font(14, "bold")
    s = str(num)
    bbox = draw.textbbox((0, 0), s, font=f)
    tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
    draw.text((cx - tw // 2, cy - th // 2 - 2), s, font=f, fill=(255, 255, 255, 255))


def draw_settings_header(canvas: Image.Image, draw: ImageDraw.ImageDraw, x0: int, y0: int, x1: int, active_tab: int):
    bar_y = y0 + 44
    logo = load_logo(30, radius=7)
    canvas.alpha_composite(logo, (x0 + 22, bar_y + 10))
    draw.text((x0 + 62, bar_y + 15), "Folded Cloud", font=load_font(16, "semibold"), fill=TEXT_PRIMARY)

    # Segmented control
    tabs = ["Основные", "Хранилище", "Зеркала", "Шифрование"]
    seg_w = 432
    seg_x = (x0 + x1 - seg_w) // 2
    seg_y = bar_y + 8
    draw.rounded_rectangle((seg_x, seg_y, seg_x + seg_w, seg_y + 34), radius=9, fill=(230, 232, 237, 255))
    tw = seg_w // 4
    for i, t in enumerate(tabs):
        tx = seg_x + i * tw
        if i == active_tab:
            draw.rounded_rectangle((tx + 2, seg_y + 2, tx + tw - 2, seg_y + 32), radius=7, fill=ACCENT)
            fg = (255, 255, 255, 255)
        else:
            fg = TEXT_PRIMARY
        f = load_font(13, "medium")
        bb = draw.textbbox((0, 0), t, font=f)
        draw.text((tx + (tw - (bb[2] - bb[0])) // 2, seg_y + 9), t, font=f, fill=fg)

    # Right buttons: Finder + ?
    b_help = draw_button_right(draw, x1 - 22, seg_y + 1, "?", style="secondary", h=32, pad_x=12)
    draw_button_right(draw, b_help[0] - 8, seg_y + 1, "Finder", style="primary", h=32, pad_x=16)

    draw.line([(x0, bar_y + 52), (x1, bar_y + 52)], fill=DIVIDER, width=1)
    return bar_y + 52


# -----------------------------------------------------------------------------
# 1. Auth Login Screenshot
# -----------------------------------------------------------------------------
def gen_shot_01_auth():
    img = make_canvas(1200, 820)
    box = (240, 48, 960, 772)
    draw = draw_mac_window(img, box, title="Folded Cloud")
    x0, y0, x1, y1 = box
    cx = (x0 + x1) // 2

    img.alpha_composite(load_logo(68, radius=16), (cx - 34, y0 + 56))
    t1 = "Folded Cloud"
    f_h1 = load_font(26, "bold")
    bb = draw.textbbox((0, 0), t1, font=f_h1)
    draw.text((cx - (bb[2] - bb[0]) // 2, y0 + 136), t1, font=f_h1, fill=TEXT_PRIMARY)

    t2 = "Войдите в Telegram, чтобы подключить облачный диск в Finder"
    f_sub = load_font(14, "regular")
    bb = draw.textbbox((0, 0), t2, font=f_sub)
    draw.text((cx - (bb[2] - bb[0]) // 2, y0 + 172), t2, font=f_sub, fill=TEXT_SECONDARY)

    # Login card
    card = (x0 + 100, y0 + 214, x1 - 100, y1 - 74)
    draw.rounded_rectangle(card, radius=16, fill=CARD_BG, outline=BORDER, width=1)

    # Segmented QR / Phone
    seg = (card[0] + 32, card[1] + 24, card[2] - 32, card[1] + 62)
    draw.rounded_rectangle(seg, radius=10, fill=(238, 240, 244, 255))
    mid = (seg[0] + seg[2]) // 2
    draw.rounded_rectangle((seg[0] + 3, seg[1] + 3, mid - 2, seg[3] - 3), radius=8, fill=CARD_BG)
    draw.text((seg[0] + 82, seg[1] + 10), "QR-код", font=load_font(14, "semibold"), fill=TEXT_PRIMARY)
    draw.text((mid + 76, seg[1] + 10), "Телефон", font=load_font(14, "medium"), fill=TEXT_SECONDARY)

    # Crisp synthetic QR pattern (demo placeholder, not a real token)
    qr_size = 216
    qx, qy = cx - qr_size // 2, card[1] + 88
    draw.rounded_rectangle((qx - 14, qy - 14, qx + qr_size + 14, qy + qr_size + 14), radius=14, fill=CARD_BG, outline=BORDER, width=1)
    cells = 25
    cs = qr_size / cells
    for r in range(cells):
        for c in range(cells):
            # Finder squares
            in_tl = r < 7 and c < 7
            in_tr = r < 7 and c >= cells - 7
            in_bl = r >= cells - 7 and c < 7
            in_center = 9 <= r <= 15 and 9 <= c <= 15
            fill_cell = False
            if in_tl or in_tr or in_bl:
                lr = r if r < 7 else r - (cells - 7)
                lc = c if c < 7 else c - (cells - 7)
                if lr in (0, 6) or lc in (0, 6) or (2 <= lr <= 4 and 2 <= lc <= 4):
                    fill_cell = True
            elif not in_center:
                fill_cell = ((r * 31 + c * 17 + (r ^ c) * 13) % 11) in (0, 1, 3, 5, 7)
            if fill_cell:
                draw.rectangle((qx + c * cs, qy + r * cs, qx + (c + 1) * cs - 0.6, qy + (r + 1) * cs - 0.6), fill=(20, 22, 28, 255))
    img.alpha_composite(load_logo(46, radius=10), (cx - 23, qy + qr_size // 2 - 23))

    # Steps
    steps = [
        "1  Откройте Telegram на телефоне",
        "2  Настройки > Устройства > Подключить устройство",
        "3  Наведите камеру — подтверждение займёт 2–5 секунд",
    ]
    sy = qy + qr_size + 32
    for s in steps:
        draw.text((card[0] + 48, sy), s, font=load_font(13, "regular"), fill=TEXT_SECONDARY)
        sy += 24

    # Footer pills
    draw.text((cx - 120, y1 - 44), "TDLib  ·  Finder  ·  AES-256-GCM", font=load_font(12, "medium"), fill=TEXT_TERTIARY)

    # Numbered callout pins
    draw_pin(draw, seg[0] + 22, seg[1] + 18, 1)
    draw_pin(draw, seg[2] - 22, seg[1] + 18, 2)
    draw_pin(draw, qx + qr_size + 18, qy + 16, 3)

    img.convert("RGB").save(SHOTS_DIR / "01-auth-login.png", optimize=True)


# -----------------------------------------------------------------------------
# 2. Onboarding Storage Choice Screenshot
# -----------------------------------------------------------------------------
def gen_shot_02_onboarding():
    img = make_canvas(1200, 820)
    box = (210, 44, 990, 776)
    draw = draw_mac_window(img, box, title="Folded Cloud")
    x0, y0, x1, y1 = box
    cx = (x0 + x1) // 2

    # Step dots
    draw.rounded_rectangle((cx - 34, y0 + 52, cx - 8, y0 + 58), radius=3, fill=ACCENT)
    draw.ellipse((cx - 2, y0 + 52, cx + 6, y0 + 58), fill=(210, 214, 222, 255))
    draw.ellipse((cx + 12, y0 + 52, cx + 20, y0 + 58), fill=(210, 214, 222, 255))

    img.alpha_composite(load_logo(52, radius=12), (cx - 26, y0 + 70))
    t1 = "Настройка хранилища"
    f1 = load_font(22, "semibold")
    bb = draw.textbbox((0, 0), t1, font=f1)
    draw.text((cx - (bb[2] - bb[0]) // 2, y0 + 132), t1, font=f1, fill=TEXT_PRIMARY)

    t2 = "Аккаунт: Алексей Смирнов  ·  Premium 3.9 ГБ"
    f2 = load_font(13, "medium")
    bb = draw.textbbox((0, 0), t2, font=f2)
    draw.text((cx - (bb[2] - bb[0]) // 2, y0 + 164), t2, font=f2, fill=TEXT_SECONDARY)

    # Storage Hub card
    c1 = (x0 + 56, y0 + 206, x1 - 56, y0 + 474)
    draw.text((c1[0] + 12, c1[1] - 22), "Точка хранения в Telegram", font=load_font(12, "semibold"), fill=TEXT_SECONDARY)
    draw.rounded_rectangle(c1, radius=14, fill=CARD_BG, outline=BORDER, width=1)

    options = [
        (True, "Новый приватный канал (рекомендуемо)", "Создаётся закрытый канал без публичной ссылки и без других участников."),
        (False, "Избранное (Saved Messages)", "Хранение прямо в вашем личном чате «Избранное»."),
        (False, "Существующий закрытый канал", "Показаны только ваши приватные каналы без подписчиков (1 участник)."),
    ]
    oy = c1[1] + 22
    for idx, (sel, title, desc) in enumerate(options):
        rx = c1[0] + 24
        if sel:
            draw.ellipse((rx, oy, rx + 18, oy + 18), fill=ACCENT)
            draw.ellipse((rx + 5, oy + 5, rx + 13, oy + 13), fill=(255, 255, 255, 255))
        else:
            draw.ellipse((rx, oy, rx + 18, oy + 18), outline=(185, 190, 200, 255), width=2)
        draw.text((rx + 28, oy - 1), title, font=load_font(14, "semibold" if sel else "medium"), fill=TEXT_PRIMARY)
        draw.text((rx + 28, oy + 20), desc, font=load_font(12, "regular"), fill=TEXT_SECONDARY)
        if idx == 0:
            # Input box
            draw.rounded_rectangle((rx + 28, oy + 42, c1[2] - 28, oy + 72), radius=7, fill=(250, 251, 253, 255), outline=(205, 210, 220, 255), width=1)
            draw.text((rx + 40, oy + 49), "Folded Cloud Storage", font=load_font(13, "regular"), fill=TEXT_PRIMARY)
            oy += 92
        else:
            oy += 58

    # E2EE Card
    c2 = (x0 + 56, y0 + 516, x1 - 56, y0 + 640)
    draw.text((c2[0] + 12, c2[1] - 22), "Шифрование (E2EE)", font=load_font(12, "semibold"), fill=TEXT_SECONDARY)
    draw.rounded_rectangle(c2, radius=14, fill=CARD_BG, outline=BORDER, width=1)
    draw.text((c2[0] + 22, c2[1] + 18), "Включить сквозное шифрование AES-256-GCM", font=load_font(14, "semibold"), fill=TEXT_PRIMARY)
    draw.text((c2[0] + 22, c2[1] + 40), "Файлы шифруются на MacBook до отправки в Telegram", font=load_font(12, "regular"), fill=TEXT_SECONDARY)
    draw_switch(draw, c2[2] - 66, c2[1] + 22, on=True)
    draw.line([(c2[0] + 22, c2[1] + 72), (c2[2] - 22, c2[1] + 72)], fill=DIVIDER, width=1)
    draw.text((c2[0] + 22, c2[1] + 86), "Задать собственный мастер-пароль (иначе ключ в Keychain)", font=load_font(13, "regular"), fill=TEXT_PRIMARY)
    draw_switch(draw, c2[2] - 66, c2[1] + 84, on=False)

    # Footer
    draw.line([(x0, y1 - 64), (x1, y1 - 64)], fill=DIVIDER, width=1)
    btn = draw_button(draw, x1 - 154, y1 - 48, "Продолжить", style="primary", h=34, pad_x=20)

    draw_pin(draw, c1[2] - 22, c1[1] + 30, 1)
    draw_pin(draw, c1[2] - 22, c1[1] + 186, 2)
    draw_pin(draw, c2[2] - 90, c2[1] + 34, 3)
    draw_pin(draw, btn[0] - 22, btn[1] + 17, 4)

    img.convert("RGB").save(SHOTS_DIR / "02-onboarding-storage.png", optimize=True)


# -----------------------------------------------------------------------------
# 3. Finder Virtual Disk Screenshot
# -----------------------------------------------------------------------------
def gen_shot_03_finder():
    img = make_canvas(1320, 820)
    box = (60, 48, 1260, 772)
    draw = draw_mac_window(img, box, title="", radius=16)
    x0, y0, x1, y1 = box

    # Sidebar
    sb_x1 = x0 + 230
    draw.rounded_rectangle((x0 + 1, y0 + 1, sb_x1, y1 - 1), radius=15, fill=SIDEBAR_BG)
    draw.rectangle((sb_x1 - 16, y0 + 1, sb_x1, y1 - 1), fill=SIDEBAR_BG)
    draw.line([(sb_x1, y0), (sb_x1, y1)], fill=DIVIDER, width=1)

    # Redraw traffic lights on top of sidebar
    for idx, col in enumerate([(255, 95, 86, 255), (255, 189, 46, 255), (39, 201, 63, 255)]):
        cx = x0 + 22 + idx * 22
        draw.ellipse((cx - 6, y0 + 16, cx + 6, y0 + 28), fill=col)

    draw.text((x0 + 20, y0 + 62), "Избранное", font=load_font(12, "semibold"), fill=TEXT_TERTIARY)
    for i, label in enumerate(["Недавние", "Документы", "Загрузки", "Рабочий стол"]):
        draw.text((x0 + 26, y0 + 88 + i * 30), label, font=load_font(14, "regular"), fill=TEXT_PRIMARY)

    draw.text((x0 + 20, y0 + 234), "Места", font=load_font(12, "semibold"), fill=TEXT_TERTIARY)
    places = [("iCloud Drive", False), ("Folded Cloud", True), ("Google Drive", False), ("MacBook Pro", False)]
    for i, (label, active) in enumerate(places):
        py = y0 + 260 + i * 36
        if active:
            draw.rounded_rectangle((x0 + 12, py - 5, sb_x1 - 12, py + 27), radius=8, fill=(215, 224, 238, 255))
            img.alpha_composite(load_logo(20, radius=5), (x0 + 22, py + 1))
            draw.text((x0 + 50, py + 2), label, font=load_font(14, "semibold"), fill=TEXT_PRIMARY)
        else:
            draw.text((x0 + 26, py + 2), label, font=load_font(14, "regular"), fill=TEXT_PRIMARY)

    # Main Finder toolbar
    draw.rectangle((sb_x1 + 1, y0 + 1, x1 - 16, y0 + 56), fill=(252, 252, 254, 255))
    draw.text((sb_x1 + 24, y0 + 17), "<   >    Folded Cloud", font=load_font(16, "semibold"), fill=TEXT_PRIMARY)
    draw.line([(sb_x1, y0 + 56), (x1, y0 + 56)], fill=DIVIDER, width=1)

    # File list area
    draw.rectangle((sb_x1 + 1, y0 + 57, x1 - 1, y1 - 36), fill=CARD_BG)
    # Column headers
    headers = [("Имя", sb_x1 + 24), ("Дата изменения", sb_x1 + 420), ("Размер", sb_x1 + 610), ("Статус облака", sb_x1 + 740)]
    for h_txt, hx in headers:
        draw.text((hx, y0 + 70), h_txt, font=load_font(12, "semibold"), fill=TEXT_TERTIARY)
    draw.line([(sb_x1 + 16, y0 + 94), (x1 - 16, y0 + 94)], fill=DIVIDER, width=1)

    rows = [
        ("Проекты 2026", "Сегодня, 13:15", "—", "Зеркало Mac / Облако", (64, 156, 255, 255), "F", False),
        ("Дизайн-макеты", "Вчера, 19:40", "—", "В облаке", (64, 156, 255, 255), "F", False),
        ("Презентация_Q4.pdf", "Сегодня, 12:08", "14,2 МБ", "Скачано локально", RED, "P", True),
        ("Архив_видео_4K.mov", "25 дек, 18:10", "4,8 ГБ", "В облаке (по клику)", PURPLE, "V", False),
        ("Договор_подряда.docx", "24 дек, 10:22", "842 КБ", "E2EE · AES-256", ACCENT, "D", False),
        ("Отчёт_финансы.xlsx", "22 дек, 16:45", "1,9 МБ", "В облаке (по клику)", GREEN, "X", False),
    ]
    ry = y0 + 106
    for name, date_s, size_s, status_s, col, gl, selected in rows:
        if selected:
            draw.rounded_rectangle((sb_x1 + 12, ry - 6, x1 - 12, ry + 36), radius=8, fill=ACCENT)
            fg1, fg2 = (255, 255, 255, 255), (225, 240, 255, 255)
        else:
            fg1, fg2 = TEXT_PRIMARY, TEXT_SECONDARY
        draw_icon_tile(draw, sb_x1 + 24, ry + 1, col, gl, size=28)
        draw.text((sb_x1 + 64, ry + 6), name, font=load_font(14, "medium"), fill=fg1)
        draw.text((sb_x1 + 420, ry + 7), date_s, font=load_font(13, "regular"), fill=fg2)
        draw.text((sb_x1 + 610, ry + 7), size_s, font=load_font(13, "regular"), fill=fg2)
        draw.text((sb_x1 + 740, ry + 7), status_s, font=load_font(13, "medium"), fill=fg2)
        ry += 48

    # Offline banner callout inset (bottom right preview)
    banner = (sb_x1 + 24, y1 - 134, x1 - 24, y1 - 54)
    draw.rounded_rectangle(banner, radius=10, fill=(247, 248, 251, 255), outline=(220, 224, 232, 255), width=1)
    draw.text((banner[0] + 18, banner[1] + 14), "Если Folded Cloud закрыт, Finder показывает нативный статус:", font=load_font(12, "medium"), fill=TEXT_TERTIARY)
    draw.text((banner[0] + 18, banner[1] + 38), "«Синхронизацию этих файлов можно выполнять, только если запущен Folded Cloud.»", font=load_font(13.5, "semibold"), fill=TEXT_SECONDARY)

    # Status bar
    draw.line([(sb_x1, y1 - 36), (x1, y1 - 36)], fill=DIVIDER, width=1)
    img.alpha_composite(load_logo(18, radius=4), (sb_x1 + 20, y1 - 27))
    draw.text((sb_x1 + 46, y1 - 26), "Folded Cloud  ·  6 объектов  ·  4,82 ГБ в облаке (14,2 МБ на SSD)", font=load_font(12, "regular"), fill=TEXT_SECONDARY)

    draw_pin(draw, sb_x1 - 22, y0 + 308, 1)
    draw_pin(draw, sb_x1 + 720, y0 + 120, 2)
    draw_pin(draw, sb_x1 + 720, y0 + 216, 3)
    draw_pin(draw, banner[2] - 24, banner[1] + 24, 4)

    img.convert("RGB").save(SHOTS_DIR / "03-finder-disk.png", optimize=True)


# -----------------------------------------------------------------------------
# 4. Menu Bar Agent Popover Screenshot
# -----------------------------------------------------------------------------
def gen_shot_04_menubar():
    img = make_canvas(820, 840)
    # Simulated macOS top menu bar strip
    draw = ImageDraw.Draw(img)
    draw.rectangle((0, 0, 820, 40), fill=(250, 251, 254, 235))
    draw.line([(0, 40), (820, 40)], fill=DIVIDER, width=1)
    draw.text((24, 11), "Finder   Файл   Правка   Вид", font=load_font(14, "semibold"), fill=TEXT_PRIMARY)
    img.alpha_composite(load_logo(22, radius=5), (550, 9))
    draw.text((590, 11), "Wi-Fi   100%   Пн 14:05", font=load_font(13, "medium"), fill=TEXT_PRIMARY)

    # Popover card
    box = (210, 56, 610, 784)
    shadow = Image.new("RGBA", img.size, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle((box[0], box[1] + 10, box[2], box[3] + 12), radius=18, fill=(20, 30, 50, 50))
    shadow = shadow.filter(ImageFilter.GaussianBlur(22))
    img.alpha_composite(shadow)

    draw = ImageDraw.Draw(img)
    draw.rounded_rectangle(box, radius=18, fill=(248, 249, 252, 255), outline=(210, 214, 224, 255), width=1)
    x0, y0, x1, y1 = box

    # Header
    img.alpha_composite(load_logo(42, radius=10), (x0 + 18, y0 + 18))
    draw.text((x0 + 72, y0 + 20), "Folded Cloud", font=load_font(16, "semibold"), fill=TEXT_PRIMARY)
    draw.text((x0 + 72, y0 + 42), "Алексей Смирнов", font=load_font(12, "regular"), fill=TEXT_SECONDARY)
    draw.ellipse((x1 - 30, y0 + 34, x1 - 18, y0 + 46), fill=GREEN)

    draw.line([(x0 + 16, y0 + 76), (x1 - 16, y0 + 76)], fill=DIVIDER, width=1)

    # Active transfers block
    draw.text((x0 + 20, y0 + 90), "Активные передачи (2)", font=load_font(12, "semibold"), fill=TEXT_SECONDARY)
    draw.text((x1 - 112, y0 + 90), "Отменить все", font=load_font(12, "medium"), fill=ACCENT)

    transfers = [("Архив_видео_4K.mov", 0.64), ("Отчёт_2026.pdf", 0.28)]
    ty = y0 + 118
    for fname, pct in transfers:
        draw.text((x0 + 22, ty), f"v  {fname}", font=load_font(13, "medium"), fill=TEXT_PRIMARY)
        draw.text((x1 - 68, ty), f"{int(pct*100)}%   ×", font=load_font(12, "semibold"), fill=TEXT_SECONDARY)
        draw.rounded_rectangle((x0 + 22, ty + 24, x1 - 22, ty + 30), radius=3, fill=(224, 228, 236, 255))
        draw.rounded_rectangle((x0 + 22, ty + 24, x0 + 22 + int((x1 - x0 - 44) * pct), ty + 30), radius=3, fill=ACCENT)
        ty += 48

    # Update available banner
    ub = (x0 + 16, ty + 6, x1 - 16, ty + 62)
    draw.rounded_rectangle(ub, radius=10, fill=ACCENT_SOFT)
    draw.text((ub[0] + 14, ub[1] + 10), "Доступна версия 2.1.0", font=load_font(13, "semibold"), fill=TEXT_PRIMARY)
    draw.text((ub[0] + 14, ub[1] + 30), "Нажмите, чтобы обновиться", font=load_font(11.5, "regular"), fill=TEXT_SECONDARY)
    draw_button(draw, ub[2] - 100, ub[1] + 13, "Обновить", style="primary", h=30, pad_x=14)

    ay = ub[3] + 16
    draw.line([(x0 + 16, ay), (x1 - 16, ay)], fill=DIVIDER, width=1)
    ay += 12

    actions = [
        ("Открыть Folded Cloud в Finder", True, False),
        ("Синхронизировать сейчас", False, False),
        ("Зеркала папок…", False, False),
        ("Настройки…", False, False),
        ("Справка и частые вопросы…", False, False),
    ]
    for label, hovered, destructive in actions:
        if hovered:
            draw.rounded_rectangle((x0 + 12, ay, x1 - 12, ay + 38), radius=8, fill=ACCENT)
            fg = (255, 255, 255, 255)
        else:
            fg = RED if destructive else TEXT_PRIMARY
        draw.text((x0 + 26, ay + 10), label, font=load_font(14, "medium"), fill=fg)
        ay += 44

    draw.line([(x0 + 16, ay + 4), (x1 - 16, ay + 4)], fill=DIVIDER, width=1)
    draw.text((x0 + 26, ay + 20), "Завершить Folded Cloud", font=load_font(14, "medium"), fill=RED)

    # Pins
    draw_pin(draw, x1 + 8, y0 + 40, 1)
    draw_pin(draw, x1 + 8, y0 + 130, 2)
    draw_pin(draw, x1 + 8, ub[1] + 28, 3)
    draw_pin(draw, x1 + 8, ub[3] + 46, 4)
    draw_pin(draw, x1 + 8, ay + 28, 5)

    img.convert("RGB").save(SHOTS_DIR / "04-menubar-agent.png", optimize=True)


# -----------------------------------------------------------------------------
# 5. Settings -> General Screenshot
# -----------------------------------------------------------------------------
def gen_shot_05_settings_general():
    img = make_canvas(1320, 920)
    box = (140, 36, 1180, 884)
    draw = draw_mac_window(img, box, title="Folded Cloud")
    x0, y0, x1, y1 = box
    top = draw_settings_header(img, draw, x0, y0, x1, active_tab=0)

    cx0, cx1 = x0 + 90, x1 - 90
    y = top + 24

    # Profile card
    draw.rounded_rectangle((cx0, y, cx1, y + 78), radius=14, fill=CARD_BG, outline=BORDER, width=1)
    draw.ellipse((cx0 + 18, y + 16, cx0 + 64, y + 62), fill=ACCENT_SOFT)
    draw.text((cx0 + 34, y + 27), "А", font=load_font(20, "semibold"), fill=ACCENT)
    f_prof = load_font(15, "semibold")
    prof_name = "Алексей Смирнов"
    draw.text((cx0 + 80, y + 18), prof_name, font=f_prof, fill=TEXT_PRIMARY)
    draw_badge(draw, cx0 + 80 + text_w(draw, prof_name, f_prof) + 12, y + 16, "Premium · 3.9 ГБ", bg=(242, 232, 252, 255), fg=PURPLE)
    draw.text((cx0 + 80, y + 43), "@alexey_demo · Telegram подключён", font=load_font(12.5, "regular"), fill=TEXT_SECONDARY)
    b_out = draw_button_right(draw, cx1 - 18, y + 23, "Выйти", style="secondary", h=32, pad_x=16)
    y += 106

    # Group 1: Finder & System
    draw.text((cx0 + 14, y - 20), "Виртуальный диск в Finder", font=load_font(12.5, "semibold"), fill=TEXT_SECONDARY)
    g1_h = 256
    draw.rounded_rectangle((cx0, y, cx1, y + g1_h), radius=14, fill=CARD_BG, outline=BORDER, width=1)

    rows1 = [
        (ACCENT, "F", "Диск Folded Cloud", "Активен и синхронизирован с Finder", "finder_btns"),
        (INDIGO, "T", "Точка хранения в Telegram", "Folded Cloud Storage · только вы", "hub_badge"),
        (TEAL, "sync", "Синхронизация с Telegram", "48 файлов · 6,4 ГБ", "sync_btn"),
        ((132, 138, 148, 255), "power", "Запускать при входе в macOS", "Работает тихо в строке меню без иконки в Dock", "switch_on"),
    ]
    ry = y
    b_reconn_x = cx1 - 240
    b_hub_x = cx1 - 120
    b_sync_x = cx1 - 160
    for i, (col, gl, title, sub, acc) in enumerate(rows1):
        draw_icon_tile(draw, cx0 + 16, ry + 15, col, gl, size=34)
        draw.text((cx0 + 62, ry + 14), title, font=load_font(14, "medium"), fill=TEXT_PRIMARY)
        draw.text((cx0 + 62, ry + 35), sub, font=load_font(12, "regular"), fill=TEXT_SECONDARY)
        if acc == "finder_btns":
            b_open = draw_button_right(draw, cx1 - 18, ry + 16, "Открыть", style="primary", h=32, pad_x=16)
            b_rec = draw_button_right(draw, b_open[0] - 8, ry + 16, "Переподключить", style="secondary", h=32, pad_x=14)
            b_reconn_x = b_rec[0]
        elif acc == "hub_badge":
            bw = text_w(draw, "Приватный", load_font(12, "medium")) + 16
            draw_badge(draw, cx1 - 18 - bw, ry + 20, "Приватный", bg=(232, 247, 236, 255), fg=(28, 155, 68, 255))
            b_hub_x = cx1 - 18 - bw
        elif acc == "sync_btn":
            b_sync = draw_button_right(draw, cx1 - 18, ry + 16, "Синхронизировать", style="secondary", h=32, pad_x=14)
            b_sync_x = b_sync[0]
        elif acc == "switch_on":
            draw_switch(draw, cx1 - 62, ry + 20, on=True)
        if i < len(rows1) - 1:
            draw.line([(cx0 + 62, ry + 64), (cx1 - 14, ry + 64)], fill=DIVIDER, width=1)
        ry += 64

    y += g1_h + 36

    # Group 2: Updates
    draw.text((cx0 + 14, y - 20), "Обновления приложения", font=load_font(12.5, "semibold"), fill=TEXT_SECONDARY)
    g2_h = 192
    draw.rounded_rectangle((cx0, y, cx1, y + g2_h), radius=14, fill=CARD_BG, outline=BORDER, width=1)
    rows2 = [
        (ACCENT, "download", "Версия 2.0.0", "Установлена последняя версия", "check_btn"),
        (INDIGO, "!", "Автоматически проверять обновления", "Уведомлять при выходе нового релиза на GitHub", "switch_on"),
        (TEAL, "auto", "Автоматически устанавливать обновления", "Скачивает, проверяет SHA-256 и обновляет в фоне", "switch_on"),
    ]
    ry2 = y
    b_chk_x = cx1 - 120
    for i, (col, gl, title, sub, acc) in enumerate(rows2):
        draw_icon_tile(draw, cx0 + 16, ry2 + 15, col, gl, size=34)
        draw.text((cx0 + 62, ry2 + 14), title, font=load_font(14, "medium"), fill=TEXT_PRIMARY)
        draw.text((cx0 + 62, ry2 + 35), sub, font=load_font(12, "regular"), fill=TEXT_SECONDARY)
        if acc == "check_btn":
            b_chk = draw_button_right(draw, cx1 - 18, ry2 + 16, "Проверить", style="secondary", h=32, pad_x=16)
            b_chk_x = b_chk[0]
        else:
            draw_switch(draw, cx1 - 62, ry2 + 20, on=True)
        if i < len(rows2) - 1:
            draw.line([(cx0 + 62, ry2 + 64), (cx1 - 14, ry2 + 64)], fill=DIVIDER, width=1)
        ry2 += 64

    # Callout pins
    draw_pin(draw, x1 - 160, y0 + 68, 1)
    draw_pin(draw, b_out[0] - 22, b_out[1] + 16, 2)
    draw_pin(draw, b_reconn_x - 22, top + 162, 3)
    draw_pin(draw, b_hub_x - 22, top + 226, 4)
    draw_pin(draw, b_sync_x - 22, top + 290, 5)
    draw_pin(draw, b_chk_x - 22, y + 32, 6)

    img.convert("RGB").save(SHOTS_DIR / "05-settings-general.png", optimize=True)


# -----------------------------------------------------------------------------
# 6. Settings -> Storage Screenshot
# -----------------------------------------------------------------------------
def gen_shot_06_settings_storage():
    img = make_canvas(1320, 760)
    box = (140, 36, 1180, 724)
    draw = draw_mac_window(img, box, title="Folded Cloud")
    x0, y0, x1, y1 = box
    top = draw_settings_header(img, draw, x0, y0, x1, active_tab=1)

    cx0, cx1 = x0 + 90, x1 - 90
    y = top + 40
    draw.text((cx0 + 14, y - 22), "Кэш и производительность", font=load_font(12.5, "semibold"), fill=TEXT_SECONDARY)
    card_h = 310
    draw.rounded_rectangle((cx0, y, cx1, y + card_h), radius=14, fill=CARD_BG, outline=BORDER, width=1)

    # Cache bar
    draw.text((cx0 + 20, y + 18), "Локальный кэш на SSD", font=load_font(14, "medium"), fill=TEXT_PRIMARY)
    draw.text((cx1 - 140, y + 18), "1,4 ГБ из 10 ГБ", font=load_font(13, "regular"), fill=TEXT_SECONDARY)
    draw.rounded_rectangle((cx0 + 20, y + 48, cx1 - 20, y + 58), radius=5, fill=(230, 233, 240, 255))
    draw.rounded_rectangle((cx0 + 20, y + 48, cx0 + 20 + int((cx1 - cx0 - 40) * 0.14), y + 58), radius=5, fill=ACCENT)
    draw.line([(cx0 + 20, y + 78), (cx1 - 20, y + 78)], fill=DIVIDER, width=1)

    rows = [
        (ORANGE, "D", "Лимит кэша на SSD", "Автоматическая очистка старых копий (LRU)", "cache_ctrl"),
        (INDIGO, "threads", "Потоки загрузки", "Одновременных частей при передаче", "threads"),
        (TEAL, "chunks", "Размер части файла", "Для файлов больше лимита Telegram", "chunk"),
    ]
    ry = y + 84
    for i, (col, gl, title, sub, acc) in enumerate(rows):
        draw_icon_tile(draw, cx0 + 18, ry + 18, col, gl, size=34)
        draw.text((cx0 + 64, ry + 17), title, font=load_font(14, "medium"), fill=TEXT_PRIMARY)
        draw.text((cx0 + 64, ry + 38), sub, font=load_font(12, "regular"), fill=TEXT_SECONDARY)
        if acc == "cache_ctrl":
            b_clr = draw_button_right(draw, cx1 - 18, ry + 18, "Очистить", style="secondary", h=32, pad_x=14)
            b_lim = draw_button_right(draw, b_clr[0] - 8, ry + 18, "10 ГБ  − +", style="secondary", h=32, pad_x=12)
            draw_pin(draw, b_lim[0] - 22, ry + 34, 1)
        elif acc == "threads":
            b_thr = draw_button_right(draw, cx1 - 18, ry + 18, "3   − +", style="secondary", h=32, pad_x=16)
            draw_pin(draw, b_thr[0] - 22, ry + 34, 2)
        elif acc == "chunk":
            b_chk = draw_button_right(draw, cx1 - 18, ry + 18, "3.9 ГБ (Premium)  v", style="secondary", h=32, pad_x=14)
            draw_pin(draw, b_chk[0] - 22, ry + 34, 3)
        if i < len(rows) - 1:
            draw.line([(cx0 + 64, ry + 72), (cx1 - 16, ry + 72)], fill=DIVIDER, width=1)
        ry += 74

    draw.text((cx0 + 14, y + card_h + 12), "Очистка кэша освобождает место на SSD, но не удаляет файлы из Telegram.", font=load_font(12, "regular"), fill=TEXT_TERTIARY)
    reset_w = measure_button_w(draw, "Сбросить настройки по умолчанию", pad_x=18)
    reset_btn = draw_button(draw, (cx0 + cx1 - reset_w) // 2, y + card_h + 54, "Сбросить настройки по умолчанию", style="secondary", h=34, pad_x=18)
    draw_pin(draw, reset_btn[0] - 22, reset_btn[1] + 17, 4)

    img.convert("RGB").save(SHOTS_DIR / "06-settings-storage.png", optimize=True)


# -----------------------------------------------------------------------------
# 7. Settings -> Mirrors & Version History Screenshot
# -----------------------------------------------------------------------------
def gen_shot_07_mirrors():
    img = make_canvas(1320, 860)
    box = (120, 36, 1200, 824)
    draw = draw_mac_window(img, box, title="Folded Cloud")
    x0, y0, x1, y1 = box
    top = draw_settings_header(img, draw, x0, y0, x1, active_tab=2)

    # Subheader
    draw.text((x0 + 28, top + 18), "Зеркала папок Mac", font=load_font(17, "semibold"), fill=TEXT_PRIMARY)
    draw.text((x0 + 28, top + 44), "Двусторонняя синхронизация Mac / Облако без удаления файлов, с проверкой SHA-256 и историей версий.", font=load_font(12.5, "regular"), fill=TEXT_SECONDARY)
    add_btn = draw_button_right(draw, x1 - 28, top + 24, "+ Добавить зеркало", style="primary", h=34, pad_x=16)
    draw.line([(x0, top + 76), (x1, top + 76)], fill=DIVIDER, width=1)

    cx0, cx1 = x0 + 36, x1 - 36
    y = top + 98

    # Card 1: Active Two-Way Mirror
    c1 = (cx0, y, cx1, y + 180)
    draw.rounded_rectangle(c1, radius=14, fill=CARD_BG, outline=BORDER, width=1)
    draw_icon_tile(draw, cx0 + 20, y + 20, ACCENT, "mirror", size=42)
    f_card_t = load_font(16, "semibold")
    t1_name = "Проекты 2026"
    draw.text((cx0 + 76, y + 20), t1_name, font=f_card_t, fill=TEXT_PRIMARY)
    bx = cx0 + 76 + text_w(draw, t1_name, f_card_t) + 12
    bx += draw_badge(draw, bx, y + 18, "Двустороннее", bg=ACCENT_SOFT, fg=ACCENT) + 8
    draw_badge(draw, bx, y + 18, "Отслеживается", bg=(232, 247, 236, 255), fg=(28, 155, 68, 255))
    draw.text((cx0 + 76, y + 48), "~/Documents/Проекты 2026   ·   Облако: Проекты 2026", font=load_font(12.5, "regular"), fill=TEXT_SECONDARY)
    draw.text((cx0 + 76, y + 72), "142 файла · 1,28 ГБ · История версий включена · Синхронизировано 1 мин назад", font=load_font(12, "regular"), fill=TEXT_TERTIARY)

    draw.line([(cx0 + 20, y + 112), (cx1 - 20, y + 112)], fill=DIVIDER, width=1)
    b_ver = draw_button(draw, cx0 + 20, y + 128, "История версий", style="primary", h=32, pad_x=14)
    b_fnd = draw_button(draw, b_ver[2] + 10, y + 128, "В Finder", style="secondary", h=32, pad_x=14)
    draw_button(draw, b_fnd[2] + 10, y + 128, "Синхронизировать", style="secondary", h=32, pad_x=14)
    b_del = draw_button_right(draw, cx1 - 20, y + 128, "Удалить", style="secondary", h=32, pad_x=14)
    b_pau = draw_button_right(draw, b_del[0] - 10, y + 128, "На паузу", style="secondary", h=32, pad_x=14)

    # Card 2: Cloud Trashed Mirror
    y2 = y + 206
    c2 = (cx0, y2, cx1, y2 + 178)
    draw.rounded_rectangle(c2, radius=14, fill=CARD_BG, outline=(255, 195, 110, 255), width=1)
    draw_icon_tile(draw, cx0 + 20, y2 + 20, ORANGE, "!", size=42)
    t2_name = "Архив фото"
    draw.text((cx0 + 76, y2 + 20), t2_name, font=f_card_t, fill=TEXT_PRIMARY)
    draw_badge(draw, cx0 + 76 + text_w(draw, t2_name, f_card_t) + 12, y2 + 18, "Папка в корзине", bg=(255, 241, 218, 255), fg=(204, 110, 0, 255))
    draw.text((cx0 + 76, y2 + 48), "~/Pictures/Архив фото   ·   Синхронизация автоматически поставлена на паузу", font=load_font(12.5, "regular"), fill=TEXT_SECONDARY)

    warn = (cx0 + 20, y2 + 86, cx1 - 20, y2 + 156)
    draw.rounded_rectangle(warn, radius=10, fill=(255, 246, 232, 255))
    draw.text((warn[0] + 16, warn[1] + 14), "Облачная папка перемещена в Корзину Finder.", font=load_font(13, "semibold"), fill=(180, 95, 0, 255))
    draw.text((warn[0] + 16, warn[1] + 38), "Локальные файлы в безопасности. Восстановите папку или уберите правило.", font=load_font(12, "regular"), fill=TEXT_SECONDARY)
    b_rem = draw_button_right(draw, warn[2] - 14, warn[1] + 18, "Убрать", style="secondary", h=32, pad_x=14)
    b_res = draw_button_right(draw, b_rem[0] - 8, warn[1] + 18, "Восстановить", style="primary", h=32, pad_x=14)

    # Mode hint strip
    y3 = y2 + 206
    draw.rounded_rectangle((cx0, y3, cx1, y3 + 82), radius=12, fill=(240, 244, 251, 255), outline=BORDER, width=1)
    draw.text((cx0 + 20, y3 + 16), "Два способа подключить зеркало через «+ Добавить зеркало»:", font=load_font(13, "semibold"), fill=TEXT_PRIMARY)
    draw.text((cx0 + 20, y3 + 42), "• «С Mac в облако…» — загрузить локальную папку    • «Из облака на Mac…» — выгрузить папку на второй Mac", font=load_font(12.5, "regular"), fill=TEXT_SECONDARY)

    draw_pin(draw, add_btn[0] - 22, add_btn[1] + 17, 1)
    draw_pin(draw, b_ver[0] + (b_ver[2] - b_ver[0]) // 2, b_ver[1] - 14, 2)
    draw_pin(draw, b_pau[0] - 20, b_pau[1] + 16, 3)
    draw_pin(draw, b_res[0] - 22, b_res[1] + 16, 4)

    img.convert("RGB").save(SHOTS_DIR / "07-settings-mirrors.png", optimize=True)


# -----------------------------------------------------------------------------
# 8. Settings -> Security / E2EE Screenshot
# -----------------------------------------------------------------------------
def gen_shot_08_security():
    img = make_canvas(1320, 740)
    box = (140, 36, 1180, 704)
    draw = draw_mac_window(img, box, title="Folded Cloud")
    x0, y0, x1, y1 = box
    top = draw_settings_header(img, draw, x0, y0, x1, active_tab=3)

    cx0, cx1 = x0 + 90, x1 - 90
    y = top + 40
    draw.text((cx0 + 14, y - 22), "Сквозное шифрование (E2EE)", font=load_font(12.5, "semibold"), fill=TEXT_SECONDARY)
    card_h = 220
    draw.rounded_rectangle((cx0, y, cx1, y + card_h), radius=14, fill=CARD_BG, outline=BORDER, width=1)

    draw_icon_tile(draw, cx0 + 18, y + 18, GREEN, "lock", size=34)
    draw.text((cx0 + 64, y + 16), "Шифрование AES-256-GCM", font=load_font(14, "semibold"), fill=TEXT_PRIMARY)
    draw.text((cx0 + 64, y + 37), "Включено для новых загрузок (блоки по 1 МБ + HKDF-SHA256)", font=load_font(12, "regular"), fill=TEXT_SECONDARY)
    draw_switch(draw, cx1 - 62, y + 22, on=True)

    draw.line([(cx0 + 64, y + 72), (cx1 - 16, y + 72)], fill=DIVIDER, width=1)

    draw_icon_tile(draw, cx0 + 18, y + 90, (245, 194, 17, 255), "K", size=34)
    draw.text((cx0 + 64, y + 88), "Ключ восстановления", font=load_font(14, "semibold"), fill=TEXT_PRIMARY)
    draw.text((cx0 + 64, y + 109), "Для расшифровки файлов на другом MacBook", font=load_font(12, "regular"), fill=TEXT_SECONDARY)
    b_imp = draw_button_right(draw, cx1 - 18, y + 90, "Импорт…", style="secondary", h=32, pad_x=14)
    b_show = draw_button_right(draw, b_imp[0] - 8, y + 90, "Показать (Touch ID)", style="secondary", h=32, pad_x=14)

    draw.line([(cx0 + 18, y + 146), (cx1 - 18, y + 146)], fill=DIVIDER, width=1)
    draw.text((cx0 + 20, y + 166), "A4F9-21C8-7E03-B94D-9910-C3A2-5F81-00E4-…", font=load_font(13, "mono"), fill=TEXT_PRIMARY)
    b_copy = draw_button_right(draw, cx1 - 18, y + 158, "Копировать", style="secondary", h=32, pad_x=14)

    draw.text((cx0 + 14, y + card_h + 14), "Ключ безопасно хранится в Связке ключей macOS и никогда не отправляется в Telegram.", font=load_font(12, "regular"), fill=TEXT_TERTIARY)

    # Channel security alert example box
    y2 = y + card_h + 56
    alert = (cx0, y2, cx1, y2 + 96)
    draw.rounded_rectangle(alert, radius=14, fill=(255, 240, 239, 255), outline=(255, 180, 176, 255), width=1)
    draw_icon_tile(draw, cx0 + 18, y2 + 28, RED, "!", size=38)
    draw.text((cx0 + 70, y2 + 18), "Живой мониторинг приватности канала", font=load_font(14, "semibold"), fill=(190, 28, 22, 255))
    draw.text((cx0 + 70, y2 + 42), "Если в канал хранилища добавится посторонний или канал станет публичным,", font=load_font(12.5, "regular"), fill=TEXT_PRIMARY)
    draw.text((cx0 + 70, y2 + 62), "Folded Cloud мгновенно покажет красный баннер предупреждения в Настройках и меню-баре.", font=load_font(12.5, "regular"), fill=TEXT_SECONDARY)

    draw_pin(draw, cx1 - 82, y + 34, 1)
    draw_pin(draw, b_show[0] - 20, b_show[1] + 16, 2)
    draw_pin(draw, b_imp[0] + 40, b_imp[1] - 14, 3)
    draw_pin(draw, b_copy[0] - 20, b_copy[1] + 16, 4)

    img.convert("RGB").save(SHOTS_DIR / "08-settings-security.png", optimize=True)


# -----------------------------------------------------------------------------
# 9. Smooth 1080p Apple-Keynote-Style MP4 Video Presentation
# -----------------------------------------------------------------------------
def ease_out_cubic(t: float) -> float:
    t = max(0.0, min(1.0, t))
    return 1.0 - (1.0 - t) ** 3


def ease_in_out(t: float) -> float:
    t = max(0.0, min(1.0, t))
    return t * t * (3.0 - 2.0 * t)


def make_dark_slide_bg(w: int, h: int) -> Image.Image:
    img = Image.new("RGB", (w, h), (11, 14, 22))
    draw = ImageDraw.Draw(img)
    # Subtle top radial blue glow
    for r in range(600, 0, -24):
        alpha = int(18 * (1 - r / 600.0))
        c = (11 + alpha // 2, 14 + alpha, 22 + alpha * 2)
        draw.ellipse((w // 2 - r, -r // 2, w // 2 + r, r), fill=c)
    return img


def render_video_presentation():
    W, H = 1920, 1080
    FPS = 30
    TOTAL_SEC = 28.0
    TOTAL_FRAMES = int(TOTAL_SEC * FPS)

    bg_base = make_dark_slide_bg(W, H)
    logo_lg = load_logo(180, radius=40)
    logo_sm = load_logo(44, radius=10)

    # Preload screenshots resized for slides
    def prep_shot(filename: str, max_w: int, max_h: int) -> Image.Image:
        im = Image.open(SHOTS_DIR / filename).convert("RGBA")
        im.thumbnail((max_w, max_h), Image.Resampling.LANCZOS)
        # Round corners + subtle border
        w, h = im.size
        mask = Image.new("L", (w, h), 0)
        ImageDraw.Draw(mask).rounded_rectangle((0, 0, w, h), radius=20, fill=255)
        out = Image.new("RGBA", (w, h), (0, 0, 0, 0))
        out.paste(im, (0, 0), mask)
        return out

    shot_finder = prep_shot("03-finder-disk.png", 1080, 680)
    shot_security = prep_shot("08-settings-security.png", 1040, 650)
    shot_mirrors = prep_shot("07-settings-mirrors.png", 1060, 680)
    shot_menubar = prep_shot("04-menubar-agent.png", 560, 680)
    shot_general = prep_shot("05-settings-general.png", 820, 660)

    f_hero = load_font(82, "bold")
    f_h1 = load_font(54, "bold")
    f_sub = load_font(28, "regular")
    f_pill = load_font(22, "semibold")
    f_bullet = load_font(24, "medium")
    f_small = load_font(19, "medium")

    def draw_centered(draw, text, y, font, color):
        bb = draw.textbbox((0, 0), text, font=font)
        draw.text(((W - (bb[2] - bb[0])) // 2, y), text, font=font, fill=color)

    def render_feature_slide(local_t: float, duration: float, tag: str, headline: str, bullets: list[str], shot: Image.Image, accent=(10, 132, 255)) -> Image.Image:
        frame = bg_base.copy().convert("RGBA")
        draw = ImageDraw.Draw(frame)

        p_in = ease_out_cubic(min(1.0, local_t / 0.75))
        slide_x = int((1.0 - p_in) * 60)

        # Left column text
        lx = 110 - slide_x // 2
        # Tag pill
        bb = draw.textbbox((0, 0), tag, font=f_pill)
        pw = bb[2] - bb[0] + 34
        draw.rounded_rectangle((lx, 210, lx + pw, 256), radius=23, fill=(accent[0], accent[1], accent[2], 42), outline=(accent[0], accent[1], accent[2], 140), width=1)
        draw.text((lx + 17, 220), tag, font=f_pill, fill=(130, 195, 255, 255))

        # Headline (multiline support)
        hy = 288
        for line in headline.split("\n"):
            draw.text((lx, hy), line, font=f_h1, fill=(248, 250, 255, 255))
            hy += 66

        # Bullets with staggered entrance
        by = hy + 28
        for idx, b in enumerate(bullets):
            bp = ease_out_cubic(min(1.0, max(0.0, (local_t - 0.25 - idx * 0.18) / 0.55)))
            bx = lx + int((1.0 - bp) * 32)
            alpha = int(255 * bp)
            if alpha > 5:
                draw.ellipse((bx, by + 11, bx + 10, by + 21), fill=(accent[0], accent[1], accent[2], alpha))
                draw.text((bx + 24, by), b, font=f_bullet, fill=(205, 214, 228, alpha))
            by += 48

        # Right column screenshot with subtle zoom
        zoom = 1.0 + 0.03 * (local_t / max(0.1, duration))
        sw, sh = int(shot.width * zoom), int(shot.height * zoom)
        scaled = shot.resize((sw, sh), Image.Resampling.BILINEAR)
        sx = W - sw - 86 + slide_x
        sy = (H - sh) // 2
        frame.alpha_composite(scaled, (sx, sy))

        # Top-left watermark
        frame.alpha_composite(logo_sm, (60, 42))
        draw.text((116, 52), "Folded Cloud", font=f_small, fill=(180, 190, 210, 220))
        return frame

    def render_scene(t: float) -> Image.Image:
        # Scene timings:
        # 0.0 - 4.5: Intro Hero
        # 4.5 - 9.5: Finder Virtual Disk
        # 9.5 - 14.5: E2EE Security
        # 14.5 - 19.5: Two-Way Mirrors & Versions
        # 19.5 - 24.0: Menu Bar & Auto-Updates
        # 24.0 - 28.0: Outro CTA
        if t < 4.5:
            frame = bg_base.copy().convert("RGBA")
            draw = ImageDraw.Draw(frame)
            p = ease_out_cubic(min(1.0, t / 0.9))
            dy = int((1.0 - p) * 40)
            frame.alpha_composite(logo_lg, (W // 2 - 90, 220 + dy))
            draw_centered(draw, "Folded Cloud", 430 + dy, f_hero, (250, 252, 255, 255))
            p2 = ease_out_cubic(min(1.0, max(0.0, (t - 0.35) / 0.8)))
            draw_centered(draw, "Нативный облачный диск в Finder для macOS на базе Telegram", 540 + int((1 - p2) * 28), f_sub, (186, 198, 220, int(255 * p2)))
            p3 = ease_out_cubic(min(1.0, max(0.0, (t - 0.8) / 0.7)))
            draw_centered(draw, "Swift 6  ·  Apple File Provider  ·  AES-256-GCM  ·  58 доказательств Lean 4", 624 + int((1 - p3) * 20), f_pill, (110, 178, 255, int(255 * p3)))
            return frame

        if t < 9.5:
            return render_feature_slide(
                t - 4.5, 5.0,
                "APPLE FILE PROVIDER",
                "Прямо в Finder,\nкак iCloud Drive",
                [
                    "В боковой панели «Места» без лишних окон",
                    "Файлы не занимают SSD — скачка по клику",
                    "Quick Look, миниатюры и нативная Корзина",
                    "Офлайн-баннер как у Google Drive",
                ],
                shot_finder,
                accent=(10, 132, 255),
            )

        if t < 14.5:
            return render_feature_slide(
                t - 9.5, 5.0,
                "СКВОЗНОЕ ШИФРОВАНИЕ E2EE",
                "Приватность\nна уровне ядра",
                [
                    "AES-256-GCM до отправки в Telegram",
                    "Ключ в Keychain с защитой Touch ID",
                    "Только закрытый канал без подписчиков",
                    "Живой алерт при посторонних или удалении",
                ],
                shot_security,
                accent=(48, 209, 88),
            )

        if t < 19.5:
            return render_feature_slide(
                t - 14.5, 5.0,
                "ДВУСТОРОННИЕ ЗЕРКАЛА",
                "Синхронизация\nнескольких Mac",
                [
                    "Режимы «С Mac в облако» и «Из облака на Mac»",
                    "3-way сверка по SHA-256 без потери правок",
                    "История версий с откатом в один клик",
                    "Защита от случайных удалений (Option B)",
                ],
                shot_mirrors,
                accent=(94, 92, 230),
            )

        if t < 24.0:
            lt = t - 19.5
            frame = bg_base.copy().convert("RGBA")
            draw = ImageDraw.Draw(frame)
            p = ease_out_cubic(min(1.0, lt / 0.7))
            draw.rounded_rectangle((110, 120, 480, 166), radius=23, fill=(48, 176, 199, 44), outline=(48, 176, 199, 150), width=1)
            draw.text((130, 130), "МЕНЮ-БАР И АВТООБНОВЛЕНИЕ", font=f_pill, fill=(130, 225, 240, 255))
            draw.text((110, 188), "Тихий агент в строке меню и обновления в один клик", font=load_font(44, "bold"), fill=(248, 250, 255, 255))
            frame.alpha_composite(shot_menubar, (130, 290 + int((1 - p) * 40)))
            frame.alpha_composite(shot_general, (760, 296 + int((1 - p) * 55)))
            frame.alpha_composite(logo_sm, (60, 42))
            draw.text((116, 52), "Folded Cloud", font=f_small, fill=(180, 190, 210, 220))
            return frame

        # Outro
        lt = t - 24.0
        frame = bg_base.copy().convert("RGBA")
        draw = ImageDraw.Draw(frame)
        p = ease_out_cubic(min(1.0, lt / 0.8))
        dy = int((1 - p) * 32)
        frame.alpha_composite(logo_lg, (W // 2 - 90, 210 + dy))
        draw_centered(draw, "Folded Cloud 2.0", 420 + dy, f_hero, (250, 252, 255, 255))
        draw_centered(draw, "Бесплатно · Открытый код · macOS 14+ (Apple Silicon)", 530 + dy, f_sub, (186, 198, 220, 255))
        # Pill CTA
        cta = "github.com/IvanWithSuccess/folded-app"
        bb = draw.textbbox((0, 0), cta, font=f_pill)
        cw = bb[2] - bb[0] + 56
        draw.rounded_rectangle((W // 2 - cw // 2, 620 + dy, W // 2 + cw // 2, 678 + dy), radius=29, fill=(10, 132, 255, 255))
        draw_centered(draw, cta, 636 + dy, f_pill, (255, 255, 255, 255))
        return frame

    # Save crisp video poster from t = 5.8s (Finder showcase) or t = 1.6s (Hero)
    poster = render_scene(1.6).convert("RGB")
    poster.save(OUT_DIR / "video-poster.png", optimize=True)

    # Stream raw RGB frames directly into ffmpeg (fast, zero temp disk explosion)
    mp4_path = OUT_DIR / "folded-presentation.mp4"
    cmd = [
        "/opt/homebrew/bin/ffmpeg",
        "-y",
        "-f", "rawvideo",
        "-vcodec", "rawvideo",
        "-pix_fmt", "rgb24",
        "-s", f"{W}x{H}",
        "-r", str(FPS),
        "-i", "-",
        "-c:v", "libx264",
        "-preset", "medium",
        "-crf", "23",
        "-pix_fmt", "yuv420p",
        "-movflags", "+faststart",
        str(mp4_path),
    ]

    boundaries = [4.5, 9.5, 14.5, 19.5, 24.0]
    xfade = 0.45

    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    assert proc.stdin is not None

    for i in range(TOTAL_FRAMES):
        t = i / FPS
        frame = render_scene(t)

        # Smooth crossfade across scene boundaries
        for b in boundaries:
            if b - xfade <= t < b:
                alpha = ease_in_out((t - (b - xfade)) / xfade)
                next_frame = render_scene(b + 0.01)
                frame = Image.blend(frame, next_frame, alpha)
                break

        # Bottom subtle timeline progress bar
        rgb = frame.convert("RGB")
        draw = ImageDraw.Draw(rgb)
        prog_w = int(W * (t / TOTAL_SEC))
        draw.rectangle((0, H - 5, W, H), fill=(28, 34, 48))
        draw.rectangle((0, H - 5, prog_w, H), fill=(10, 132, 255))

        proc.stdin.write(rgb.tobytes())

    proc.stdin.close()
    err = proc.stderr.read().decode("utf-8", errors="ignore")
    ret = proc.wait()
    if ret != 0:
        raise RuntimeError(f"ffmpeg failed ({ret}): {err}")

    size_mb = mp4_path.stat().st_size / (1024 * 1024)
    print(f"Generated {mp4_path.name} ({size_mb:.2f} MB) + 8 annotated screenshots!")


if __name__ == "__main__":
    gen_shot_01_auth()
    gen_shot_02_onboarding()
    gen_shot_03_finder()
    gen_shot_04_menubar()
    gen_shot_05_settings_general()
    gen_shot_06_settings_storage()
    gen_shot_07_mirrors()
    gen_shot_08_security()
    render_video_presentation()

