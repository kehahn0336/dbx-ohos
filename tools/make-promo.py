#!/usr/bin/env python3
# ---------------------------------------------------------------------------
# NextDB（dbx-ohos）· 生成 AGC 上架推广图
#
#   python3 tools/make-promo.py              # 两套都出
#   python3 tools/make-promo.py pc           # 只出 PC 套
#   python3 tools/make-promo.py tablet       # 只出平板套
#
# 产物：
#   release/promo/promo-1..6.png           1920×1080  → 商店「PC/2in1」设备位
#   release/promo/tablet/promo-1..6.png    1920×1280  → 商店「平板」设备位
#
# 两套共用同一份文案与截图，只是画布与版式参数不同（见 MODES）：
#   平板画布更高（1280 vs 1080），多出的高度给截图与留白，横向尺度基本沿用 PC 版
#   （画布宽度同为 1920，标题字号再放大反而会挤压右侧截图，故仅微调）。
#
# 版式：左侧文案区（标签 / 标题两行 / 副题 / 要点），右侧截图圆角卡 + 投影；
#       背景 = 淡蓝渐变 + 品牌色装饰圆；左下角品牌行（图标 + NextDB + 一句话）。
# 字体：/system/fonts/HarmonyOS_Sans_SC.ttf（正文）；标题用 FZHeiT-SC-Bold（粗体）。
#
# ⚠️ 品牌行图标必须是**新版 NextDB 图标**（蓝渐变实心方块）—— 早期版本用的是上游
#    的白底蓝紫渐变 logo，换名后不换图标会出现「NextDB 配 DBX 图标」的错配。
# ---------------------------------------------------------------------------
from PIL import Image, ImageDraw, ImageFilter, ImageFont
import os
import sys

ROOT = '/storage/Users/currentUser/project/dbx-ohos'
SHOT_DIR = f'{ROOT}/Material/上架材料/原始截图/pc'
FONT_SC = '/system/fonts/HarmonyOS_Sans_SC.ttf'
FONT_BOLD = '/system/fonts/FZHeiT-SC-Bold.ttf'

BRAND = (46, 107, 230)        # 与 app 图标一致的品牌蓝
INK = (23, 35, 61)            # 深蓝黑标题
GRAY = (90, 107, 133)         # 副题灰

APP_NAME = 'NextDB'
TAGLINE = '多数据库管理与 SQL 开发工具'

# 品牌行图标：优先用随工程入库的那份，退回图标资源包
ICON_CANDIDATES = [
    f'{ROOT}/Material/上架材料/nextdb-icon-1024.png',
    '/storage/Users/currentUser/project/HarmonyAppIcons/NextDB/png/icon-1024.png',
]

# 每张内页：(原始截图, 顶部小标签, 主标题两行, 副题, 要点列表)
SPEC = [
    ('screenshot_20260919_233351_com.han.dbx.jpg', 'SQL 编辑器',
     ['专业 SQL 编辑器', '复杂查询也顺手'],
     '语法高亮 · 智能补全 · 格式化 · 多标签会话 · 执行历史',
     ['多标签同时操作多个库', '结果表格筛选 / 排序 / 统计']),
    ('screenshot_20260919_233356_com.han.dbx.jpg', '广泛兼容',
     ['连接 80+ 数据库', '与数据源'],
     'MySQL · PostgreSQL · Oracle · 达梦 · 人大金仓 · MongoDB …',
     ['关系型与非关系型一站管理', '国产数据库开箱即用']),
    ('screenshot_20260919_233406_com.han.dbx.jpg', '数据传输',
     ['跨库数据传输', '库到库直连'],
     '批量迁移 · 断点续传 · 传输进度实时可见',
     ['表 / 视图 / 数据按需选择', '结构优先或仅数据，灵活可控']),
    ('screenshot_20260919_233448_com.han.dbx.jpg', '对象管理',
     ['数据库对象', '一站管理'],
     '表 · 视图 · 索引 · 存储过程 · 数据查询 AI',
     ['右键即达常用操作', '表结构 / DDL / 关联关系一目了然']),
    ('screenshot_20260919_233522_com.han.dbx.jpg', '多库多标签',
     ['多库多标签', '会话并行'],
     '本地数据 · 隐私无忧 · 深浅色主题',
     ['库 / 表树快速定位', '连接配置加密保存在本机']),
]

# ---------------------------------------------------------------------------
# 两套版式参数
# ---------------------------------------------------------------------------
MODES = {
    'pc': dict(
        W=1920, H=1080, OUT=f'{ROOT}/release/promo', TITLE='PC / 2in1',
        # ── 内页 · 左侧文案 ──
        tx=96,
        tag_y=130, tag_fs=30, tag_dx=28, tag_dy=9, tag_h=62, tag_line=3,
        title_fs=76, title_lh=106, title_dy=58,          # title_y = tag_y + tag_h + title_dy
        sub_fs=34, sub_lh=54, sub_wrap=500, sub_gap=26,
        pt_fs=31, pt_gap=62, pt_dot=16, pt_gap0=26,
        # ── 内页 · 右侧截图 ──
        shot_w=1010, shot_margin=66, shot_gap=56, shot_radius=20, shot_dy=-6,
        # ── 内页 · 左下品牌行 ──
        brand_bottom=110, brand_icon=64, brand_name_fs=40, brand_tag_fs=28,
        brand_name_dx=84, brand_gap=30, brand_dy_name=8, brand_dy_tag=18,
        # ── 封面（汇总页）──
        s_tag_y=96, s_tag_fs=30, s_tag_dx=28, s_tag_dy=9, s_tag_h=62,
        s_title_fs=92, s_title_lh=112, s_title_y=210,
        s_sub_fs=36, s_sub_y=462,
        s_card_x0=120, s_card_gap=28, s_card_y=570, s_card_h=190, s_card_rowgap=26,
        s_card_title_fs=33, s_card_body_fs=24, s_card_body_lh=40,
        s_card_title_dy=26, s_card_body_dy=96, s_card_pad_x=32, s_card_dot_x=30,
        s_card_dot_y=36, s_card_dot=14, s_card_title_x=62,
    ),
    'tablet': dict(
        W=1920, H=1280, OUT=f'{ROOT}/release/promo/tablet', TITLE='平板',
        tx=96,
        tag_y=270, tag_fs=32, tag_dx=30, tag_dy=11, tag_h=66, tag_line=3,
        title_fs=80, title_lh=112, title_dy=70,
        sub_fs=36, sub_lh=58, sub_wrap=520, sub_gap=36,
        pt_fs=33, pt_gap=70, pt_dot=18, pt_gap0=36,
        shot_w=1020, shot_margin=80, shot_gap=56, shot_radius=24, shot_dy=-6,
        brand_bottom=130, brand_icon=74, brand_name_fs=44, brand_tag_fs=30,
        brand_name_dx=94, brand_gap=32, brand_dy_name=8, brand_dy_tag=18,
        s_tag_y=120, s_tag_fs=32, s_tag_dx=30, s_tag_dy=11, s_tag_h=66,
        s_title_fs=96, s_title_lh=126, s_title_y=250,
        s_sub_fs=40, s_sub_y=560,
        s_card_x0=140, s_card_gap=32, s_card_y=680, s_card_h=190, s_card_rowgap=26,
        s_card_title_fs=35, s_card_body_fs=26, s_card_body_lh=42,
        s_card_title_dy=28, s_card_body_dy=100, s_card_pad_x=34, s_card_dot_x=34,
        s_card_dot_y=40, s_card_dot=16, s_card_title_x=70,
    ),
}

_font_cache = {}


def font(path, size):
    key = (path, size)
    if key not in _font_cache:
        _font_cache[key] = ImageFont.truetype(path, size)
    return _font_cache[key]


def text_w(draw, s, f):
    b = draw.textbbox((0, 0), s, font=f)
    return b[2] - b[0]


def _brand_icon():
    for p in ICON_CANDIDATES:
        if os.path.exists(p):
            return p
    raise SystemExit('找不到品牌图标，候选：\n  ' + '\n  '.join(ICON_CANDIDATES))


def rounded_shadow(base, box, radius, blur, alpha, offset):
    """柔和投影：黑圆角矩形高斯模糊后贴回。"""
    x0, y0, x1, y1 = box
    sh = Image.new('RGBA', base.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(sh)
    d.rounded_rectangle([x0 + offset, y0 + offset, x1 + offset, y1 + offset],
                        radius=radius, fill=(15, 35, 80, alpha))
    sh = sh.filter(ImageFilter.GaussianBlur(blur))
    base.alpha_composite(sh)


def rounded_shot(shot_path, target_w, radius):
    """截图 → 等比缩放 + 圆角。返回 (Image, w, h)。"""
    im = Image.open(shot_path).convert('RGB')
    r = target_w / im.width
    w, h = target_w, round(im.height * r)
    im = im.resize((w, h), Image.LANCZOS)
    mask = Image.new('L', (w, h), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, w, h], radius=radius, fill=255)
    out = Image.new('RGBA', (w, h))
    out.paste(im, (0, 0), mask)
    return out, w, h


def promo_bg(M):
    """公共背景：垂直渐变 + 品牌色装饰圆。返回 (base, draw)。"""
    W, H = M['W'], M['H']
    base = Image.new('RGBA', (W, H))
    top, bottom = (247, 250, 255), (231, 238, 251)
    d0 = ImageDraw.Draw(base)
    for y in range(H):
        t = y / H
        d0.line([(0, y), (W, y)],
                fill=tuple(round(top[i] + (bottom[i] - top[i]) * t) for i in range(3)))
    deco = Image.new('RGBA', (W, H), (0, 0, 0, 0))
    dd = ImageDraw.Draw(deco)
    dd.ellipse([W - 620, -260, W + 240, 620], fill=BRAND + (16,))
    dd.ellipse([-320, H - 420, 360, H + 260], fill=BRAND + (13,))
    dd.ellipse([120, -170, 560, 270], fill=BRAND + (8,))
    base.alpha_composite(deco.filter(ImageFilter.GaussianBlur(6)))
    return base, ImageDraw.Draw(base)


def brand_row(base, d, M):
    """左下角品牌行（图标 + NextDB + 一句话）。文字 x 按实测字宽排，避免与名字重叠。"""
    H, tx = M['H'], M['tx']
    ic = M['brand_icon']
    icon = Image.open(_brand_icon()).convert('RGBA').resize((ic, ic), Image.LANCZOS)
    y = H - M['brand_bottom']
    base.alpha_composite(icon, (tx, y))
    f_name = font(FONT_BOLD, M['brand_name_fs'])
    nx = tx + M['brand_name_dx']
    d.text((nx, y + M['brand_dy_name']), APP_NAME, font=f_name, fill=INK)
    tw = text_w(d, APP_NAME, f_name)
    d.text((nx + tw + M['brand_gap'], y + M['brand_dy_tag']), TAGLINE,
           font=font(FONT_SC, M['brand_tag_fs']), fill=GRAY)


def make_summary(M):
    """第 1 张：汇总介绍（无截图，功能总览卡片栅格，居中排版）。"""
    W = M['W']
    base, d = promo_bg(M)

    # 顶部小标签（居中胶囊）
    tag = f'{APP_NAME} · 一站式数据库工作台'
    f_tag = font(FONT_SC, M['s_tag_fs'])
    tw = text_w(d, tag, f_tag)
    pad, dy = M['s_tag_dx'], M['s_tag_dy']
    x0 = (W - tw - pad * 2) // 2
    y0 = M['s_tag_y']
    d.rounded_rectangle([x0, y0, x0 + tw + pad * 2, y0 + M['s_tag_h']],
                        radius=M['s_tag_h'] // 2, outline=BRAND, width=3)
    d.text((x0 + pad, y0 + dy), tag, font=f_tag, fill=BRAND)

    # 主标题 + 副题（居中）
    t1, t2 = '一站式多数据库管理', '与 SQL 开发工具'
    f_h = font(FONT_BOLD, M['s_title_fs'])
    d.text(((W - text_w(d, t1, f_h)) // 2, M['s_title_y']), t1, font=f_h, fill=INK)
    d.text(((W - text_w(d, t2, f_h)) // 2, M['s_title_y'] + M['s_title_lh']), t2,
           font=f_h, fill=INK)
    sub = '连接 80+ 数据库与数据源 · 国产数据库开箱即用 · 数据保存在本机'
    f_s = font(FONT_SC, M['s_sub_fs'])
    d.text(((W - text_w(d, sub, f_s)) // 2, M['s_sub_y']), sub, font=f_s, fill=GRAY)

    # 2×3 功能卡片栅格
    cards = [
        ('广泛兼容', '连接 80+ 数据库与数据源\n关系型 / 文档 / KV / 向量 / 时序'),
        ('专业 SQL 编辑器', '语法高亮 · 智能补全 · 格式化\n多标签会话 · 执行历史'),
        ('跨库数据传输', '批量迁移 · 断点续传\n传输进度实时可见'),
        ('对象一站管理', '表 / 视图 / 索引 / 存储过程\n右键即达常用操作'),
        ('多库多标签', '会话并行 · 库表树快速定位\n深浅色主题'),
        ('数据查询 AI（可选）', '默认关闭 · 自配模型服务\n连接配置加密保存在本机'),
    ]
    cols, gap = 3, M['s_card_gap']
    cw = (W - 2 * M['s_card_x0'] - (cols - 1) * gap) // cols
    ch = M['s_card_h']
    gy = M['s_card_y']
    f_ct = font(FONT_BOLD, M['s_card_title_fs'])
    f_cb = font(FONT_SC, M['s_card_body_fs'])
    for i, (t, b) in enumerate(cards):
        cx = M['s_card_x0'] + (i % cols) * (cw + gap)
        cy = gy + (i // cols) * (ch + M['s_card_rowgap'])
        sh = Image.new('RGBA', base.size, (0, 0, 0, 0))
        ImageDraw.Draw(sh).rounded_rectangle([cx + 4, cy + 6, cx + cw + 4, cy + ch + 6],
                                             radius=18, fill=(15, 35, 80, 36))
        base.alpha_composite(sh.filter(ImageFilter.GaussianBlur(10)))
        d.rounded_rectangle([cx, cy, cx + cw, cy + ch], radius=18,
                            fill=(255, 255, 255, 235), outline=(213, 226, 245), width=2)
        dd = M['s_card_dot']
        d.ellipse([cx + M['s_card_dot_x'], cy + M['s_card_dot_y'],
                   cx + M['s_card_dot_x'] + dd, cy + M['s_card_dot_y'] + dd], fill=BRAND)
        d.text((cx + M['s_card_title_x'], cy + M['s_card_title_dy']), t, font=f_ct, fill=INK)
        yy = cy + M['s_card_body_dy']
        for line in b.split('\n'):
            d.text((cx + M['s_card_pad_x'], yy), line, font=f_cb, fill=GRAY)
            yy += M['s_card_body_lh']

    brand_row(base, d, M)
    out = f"{M['OUT']}/promo-1.png"
    base.convert('RGB').save(out)
    print(f'  ✓ {out}  {os.path.getsize(out) // 1024} KB')


def make(idx, shot, tag, lines, sub, points, M):
    W, H = M['W'], M['H']
    base, d = promo_bg(M)
    d = ImageDraw.Draw(base)

    # ── 左侧文案区 ──
    tx = M['tx']
    f_tag = font(FONT_SC, M['tag_fs'])
    tw = text_w(d, tag, f_tag)
    pad, dy = M['tag_dx'], M['tag_dy']
    ty = M['tag_y']
    d.rounded_rectangle([tx, ty, tx + tw + pad * 2, ty + M['tag_h']],
                        radius=M['tag_h'] // 2, outline=BRAND, width=M['tag_line'])
    d.text((tx + pad, ty + dy), tag, font=f_tag, fill=BRAND)

    # 主标题（两行粗体）
    f_h = font(FONT_BOLD, M['title_fs'])
    y = ty + M['tag_h'] + M['title_dy']
    title_w_max = max(text_w(d, l, f_h) for l in lines)
    for line in lines:
        d.text((tx, y), line, font=f_h, fill=INK)
        y += M['title_lh']
    y -= M['title_lh']                       # 回到最后一行基线

    # 副题（可能过长则换行）
    f_s = font(FONT_SC, M['sub_fs'])
    words, cur, subs = sub.split(' '), '', []
    for w_ in words:
        t = (cur + ' ' + w_).strip()
        if text_w(d, t, f_s) > M['sub_wrap'] and cur:
            subs.append(cur); cur = w_
        else:
            cur = t
    subs.append(cur)
    y += M['title_lh'] + M['sub_gap']
    for line in subs:
        d.text((tx, y), line, font=f_s, fill=GRAY)
        y += M['sub_lh']

    # 要点（品牌色圆点）
    f_p = font(FONT_SC, M['pt_fs'])
    y += M['pt_gap0']
    len_pt_max = 0
    for p in points:
        d.ellipse([tx + 2, y + 16, tx + 2 + M['pt_dot'], y + 16 + M['pt_dot']], fill=BRAND)
        d.text((tx + 38, y), p, font=f_p, fill=INK)
        len_pt_max = max(len_pt_max, text_w(d, p, f_p) + 38)
        y += M['pt_gap']

    # ── 右侧截图卡（含投影）──
    # 横向不重叠：文字列右边界与「画布右边距」取较大者作为截图左边界，
    # 空间不够时自动收窄截图（画布宽度固定 1920，标题最宽的一行才是真约束）
    text_right = tx + max(title_w_max, len_pt_max) + M['shot_gap']
    sx = max(text_right, W - M['shot_w'] - M['shot_margin'])
    sw_target = min(M['shot_w'], W - M['shot_margin'] - sx)
    shot_img, sw, sh_ = rounded_shot(f'{SHOT_DIR}/{shot}', sw_target, M['shot_radius'])
    sy = (H - sh_) // 2 + M['shot_dy']     # 光学微调：考虑投影，视觉重心略上移
    rounded_shadow(base, (sx, sy, sx + sw, sy + sh_), radius=M['shot_radius'] + 4,
                   blur=42, alpha=70, offset=0)
    d.rounded_rectangle([sx - 1, sy - 1, sx + sw + 1, sy + sh_ + 1],
                        radius=M['shot_radius'] + 1, outline=(255, 255, 255, 255), width=2)
    base.alpha_composite(shot_img, (sx, sy))

    brand_row(base, d, M)

    out = f"{M['OUT']}/promo-{idx}.png"
    base.convert('RGB').save(out)
    print(f'  ✓ {out}  {os.path.getsize(out) // 1024} KB   '
          f'[文案右缘 {int(text_right)} / 截图 x={sx} w={sw} h={sh_} y={sy}]')


def run(mode):
    M = MODES[mode]
    os.makedirs(M['OUT'], exist_ok=True)
    print(f'=== {mode}（{M["TITLE"]} {M["W"]}×{M["H"]}）-> {M["OUT"]}')
    make_summary(M)
    for i, (shot, tag, lines, sub, points) in enumerate(SPEC, 2):
        make(i, shot, tag, lines, sub, points, M)


def main():
    arg = (sys.argv[1] if len(sys.argv) > 1 else 'all').lower()
    if arg in ('all', ''):
        for m in ('pc', 'tablet'):
            run(m)
    elif arg in MODES:
        run(arg)
    else:
        raise SystemExit(__doc__ and f'未知模式：{arg}（可用：all / pc / tablet）')


if __name__ == '__main__':
    main()
