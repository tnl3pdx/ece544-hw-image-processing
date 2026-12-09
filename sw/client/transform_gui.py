#!/usr/bin/env python3
"""transform_gui.py: GUI front end for transform.py

Pick an input image, tick any point operations to run before or after the
transform, then press a transform button. The image is sent to the FPGA, processed, read back and shown
next to the input. The Theme button switches between the looks in
themes.py; the choice is remembered between runs.

Needs Tkinter, Pillow and pyserial. Run it from the sw/client folder so it can
import transform.py and themes.py:
    python transform_gui.py
"""
import json
import queue
import threading
import time
import tkinter as tk
import tkinter.font as tkfont
from pathlib import Path
from tkinter import filedialog

import serial
from PIL import Image, ImageTk

import themes
import transform as hip

DEFAULT_PORT = "/dev/ttyUSB1"
PLACEHOLDER = (640, 480)        # box shape before an image is loaded
SETTINGS_FILE = Path.home() / ".config" / "fpga-transform-gui.json"
KERNEL_LABELS = {"log5": "LoG", "motion5": "Motion"}


def kernel_label(preset):
    """Button text for a kernel preset: the name without its size suffix."""
    return KERNEL_LABELS.get(preset, preset.rstrip("5").capitalize())


WEIGHT_NAMES = {"bt601": "BT.601", "bt709": "BT.709", "average": "Average",
                "red": "Red only", "green": "Green only", "blue": "Blue only"}


def load_theme_name():
    try:
        name = json.loads(SETTINGS_FILE.read_text()).get("theme")
    except (OSError, ValueError, AttributeError):
        name = None
    return name if name in themes.THEMES else themes.DEFAULT_THEME


def save_theme_name(name):
    try:
        SETTINGS_FILE.parent.mkdir(parents=True, exist_ok=True)
        SETTINGS_FILE.write_text(json.dumps({"theme": name}))
    except OSError:
        pass                    # not remembering the theme is harmless


class TransformApp:
    def __init__(self, root):
        self.root = root
        root.title("FPGA Image Transform")

        # State that survives a theme change.
        self.input_img = None       # PIL image sent to the board
        self.output_img = None      # last PIL image read back
        self.results = queue.Queue()
        self.busy = False
        self.progress = {"send": (0, 1), "receive": (0, 1)}
        self.path_full = "No image selected"
        self.port_var = tk.StringVar(value=DEFAULT_PORT)
        self.pre_grey = tk.BooleanVar(value=False)
        self.pre_thresh = tk.BooleanVar(value=False)
        self.post_grey = tk.BooleanVar(value=False)
        self.post_thresh = tk.BooleanVar(value=False)
        self.threshold_var = tk.IntVar(value=hip.DEFAULT_CFG["threshold"])
        self.weight_vars = [tk.IntVar(value=w) for w in hip.DEFAULT_CFG["rgb"]]
        self.status_var = tk.StringVar(value="Open an image to start.")
        self.theme_var = tk.StringVar(value=load_theme_name())

        self.canvas = None
        self.theme_menu = None
        self.ui_traces = []         # (variable, trace id) added by the current interface
        self.pending_layout = None
        self.build_ui(first=True)
        self.root.after(100, self.poll_results)

    # --- building the interface ----------------------------------------------

    def trace(self, var, callback):
        """Follow var for the current interface only; build_ui's teardown removes it."""
        self.ui_traces.append((var, var.trace_add("write", lambda *a: callback())))

    def set_theme(self, name):
        save_theme_name(name)
        self.teardown_ui()
        self.build_ui()

    def teardown_ui(self):
        if self.pending_layout:
            self.root.after_cancel(self.pending_layout)
            self.pending_layout = None
        for var, tid in self.ui_traces:
            var.trace_remove("write", tid)
        self.ui_traces = []
        self.theme_menu.destroy()
        self.weights_menu.destroy()
        self.canvas.destroy()

    def build_ui(self, first=False):
        root = self.root
        theme = self.theme = themes.THEMES[self.theme_var.get()]
        self.status_width = 0
        self.image_area = None

        family = themes.pick_family(root, theme.fonts)
        self.font = tkfont.Font(root, family=family, size=10)
        self.bold = tkfont.Font(root, family=family, size=10, weight="bold")
        self.heading = tkfont.Font(root, family=family, size=12, weight="bold")
        line = self.font.metrics("linespace")
        # Everything is sized from the rendered font height, so HiDPI screens
        # work even when Tk's own scaling factor reports a normal display.
        S = self.S = max(1.0, line / 17)
        self.M = round(12 * S)          # margin between panels
        self.pad = round(10 * S)        # padding inside panels
        self.gap = round(6 * S)
        self.rim = round(6 * S)         # rim around each image
        self.btn_h = line + round(14 * S)
        self.top_h = self.btn_h + 2 * self.pad
        self.status_h = line + 2 * self.gap

        c = self.canvas = tk.Canvas(root, highlightthickness=0, borderwidth=0, background=theme.base)
        c.pack(fill="both", expand=True)
        self.bg_item = c.create_image(0, 0, anchor="nw")
        self.bg_photo = None

        def button(text, command, font=self.font, width=None, palette="primary"):
            width = width or font.measure(text) + round(36 * S)
            return themes.CanvasButton(c, theme, text, command, font, (width, self.btn_h), palette, S)

        def text(**kw):
            return c.create_text(0, 0, font=kw.pop("font", self.font), fill=kw.pop("fill", theme.ink), **kw)

        # Top bar: file selector, theme, port, save.
        self.open_btn = button("Open image…", self.open_image, font=self.bold, palette="accent")
        self.path_text = text(anchor="w")
        theme_w = max(self.font.measure(f"Theme: {n} ▾") for n in themes.THEMES) + round(36 * S)
        self.theme_btn = button(f"Theme: {theme.name} ▾", self.show_theme_menu, width=theme_w)
        self.theme_menu = tk.Menu(root, tearoff=0, font=self.font, **theme.menu)
        for name in themes.THEMES:
            self.theme_menu.add_radiobutton(label=name, variable=self.theme_var, value=name,
                                            command=lambda n=name: root.after_idle(self.set_theme, n))
        self.port_label = text(anchor="e", text="Port:")
        self.port_entry = tk.Entry(c, textvariable=self.port_var, width=14, font=self.font, relief="flat",
                                   highlightthickness=max(1, round(S)), **theme.entry)
        self.port_win = c.create_window(0, 0, anchor="e", window=self.port_entry)
        self.save_btn = button("Save output…", self.save_output)
        self.save_btn.set_enabled(self.output_img is not None)

        # Side column: the spatial stage as buttons, and the point operations
        # before and after it as checkboxes that apply to every button.
        # Buttons sit two to a row: the basics, then a grid per kernel size.
        groups = [(None, [("Passthrough", "Passthrough", {}), ("Sobel", "Sobel", {"spatial": 1})])]
        for size in (3, 5):
            groups.append((f"{size}×{size} kernels", [
                (kernel_label(name), f"{kernel_label(name)} {size}×{size}",
                 {"spatial": 2, "kernel": k, "scale": sc})
                for name, (k, sc) in hip.KERNEL_PRESETS.items()
                if name != "identity" and len(k) == size * size]))
        label_w = max(self.font.measure(label) for _, items in groups for label, _, _ in items)
        self.side_inner = max(2 * (label_w + round(28 * S)) + self.gap,
                              max(self.font.measure(f"Weights: {n} ▾") for n in WEIGHT_NAMES.values())
                              + round(36 * S),
                              self.heading.measure("Before the transform"), round(150 * S))
        self.side_w = self.side_inner + 2 * self.pad

        self.transform_title = text(anchor="nw", font=self.heading, text="Transform")
        half = (self.side_inner - self.gap) // 2
        self.buttons = []
        self.button_groups = []         # (subheading item or None, buttons laid out two per row)
        for title, items in groups:
            row = [button(label, lambda n=name, o=ops: self.run(n, **o), width=half)
                   for label, name, ops in items]
            self.buttons += row
            self.button_groups.append((title and text(anchor="nw", font=self.bold, fill=theme.ink_soft,
                                                      text=title), row))
        self.check_groups = []
        for title, grey, thresh in [("Before the transform", self.pre_grey, self.pre_thresh),
                                    ("After the transform", self.post_grey, self.post_thresh)]:
            self.check_groups.append((
                text(anchor="nw", font=self.heading, text=title),
                [themes.CanvasCheck(c, theme, "Greyscale", grey, self.font, line, self.trace),
                 themes.CanvasCheck(c, theme, "Threshold", thresh, self.font, line, self.trace)]))
        self.thresh_label = text(anchor="nw", text="Threshold")
        self.thresh_value = text(anchor="ne", font=self.bold, text=str(self.threshold_var.get()))
        self.trace(self.threshold_var,
                   lambda: c.itemconfigure(self.thresh_value, text=str(self.threshold_var.get())))
        self.slider = themes.CanvasSlider(c, theme, self.threshold_var, 0, 255, self.side_inner,
                                          round(20 * S), self.trace)

        # Greyscale weights: a preset menu, then one slider per channel.
        self.weights_btn = button(self.weights_label(), lambda: self.show_menu(self.weights_menu,
                                                                               self.weights_btn),
                                  width=self.side_inner)
        self.weights_menu = tk.Menu(root, tearoff=0, font=self.font, **theme.menu)
        for key, name in WEIGHT_NAMES.items():
            weights = hip.GREY_WEIGHT_PRESETS[key]
            self.weights_menu.add_command(label="{}   ({} {} {})".format(name, *weights),
                                          command=lambda w=weights: self.set_weights(w))
        self.chan_w = max(self.bold.measure(ch) for ch in "RGB")
        slider_w = self.side_inner - self.chan_w - self.bold.measure("255") - 2 * self.gap
        self.weight_rows = []
        for ch, var in zip("RGB", self.weight_vars):
            value = text(anchor="e", text=str(var.get()))
            self.weight_rows.append((text(anchor="w", font=self.bold, text=ch),
                                     themes.CanvasSlider(c, theme, var, 0, 255, slider_w, round(16 * S),
                                                         self.trace),
                                     value))
            self.trace(var, lambda v=var, item=value: self.weight_changed(v, item))

        def color(rgb):
            return "#{:02x}{:02x}{:02x}".format(*rgb[:3])

        self.progress_rows = {}
        for phase, label in (("send", "Sending"), ("receive", "Receiving")):
            self.progress_rows[phase] = {
                "label": text(anchor="nw", text=label),
                "value": text(anchor="ne", font=self.bold),
                "track": c.create_rectangle(0, 0, 0, 0, fill=color(theme.slider["groove"][0]),
                                            outline=color(theme.slider["groove"][2])),
                "fill": c.create_rectangle(0, 0, 0, 0, fill=color(theme.slider["fill"][1]),
                                           outline=""),
            }

        # Image boxes: the frames are baked into the background; the title,
        # hint and image are canvas items on top.
        self.boxes = {}
        for name, hint in [("Input", "Open an image to start"), ("Output", "Pick a transform")]:
            self.boxes[name] = {
                "title": themes.GlowText(c, theme, name, self.heading, anchor="sw", offset=round(1.5 * S)),
                "hint": text(text=hint, fill=theme.ink_soft),
                "item": c.create_image(0, 0, anchor="nw"),
                "photo": None,
            }

        # Status bar.
        self.status_text = text(anchor="w")
        self.trace(self.status_var, self.show_status)

        # Never shrink so far that the side column's controls are cut off.
        side_h = self.layout_side(0, 0) + 2 * self.pad
        min_h = 4 * self.M + self.top_h + side_h + self.status_h
        top_min = (self.open_btn.size[0] + round(160 * S) + theme_w + self.font.measure("Port:")
                   + self.port_entry.winfo_reqwidth() + self.save_btn.size[0] + 7 * self.pad)
        root.minsize(max(3 * self.M + self.side_w + round(300 * S), top_min + 2 * self.M), min_h)
        if first:
            root.geometry(f"{round(1100 * S)}x{min_h}")

        if self.busy:
            self.set_busy(True)
        c.bind("<Configure>", self.schedule_layout)

    def show_theme_menu(self):
        self.show_menu(self.theme_menu, self.theme_btn)

    def show_menu(self, menu, b):
        """Pop up menu just below button b."""
        menu.tk_popup(self.canvas.winfo_rootx() + int(b.x), self.canvas.winfo_rooty() + int(b.y + b.size[1]))

    def weights_label(self):
        current = tuple(v.get() for v in self.weight_vars)
        name = next((WEIGHT_NAMES[k] for k, w in hip.GREY_WEIGHT_PRESETS.items() if w == current), "Custom")
        return f"Weights: {name} ▾"

    def set_weights(self, weights):
        for var, w in zip(self.weight_vars, weights):
            var.set(w)

    def weight_changed(self, var, value_item):
        self.canvas.itemconfigure(value_item, text=str(var.get()))
        self.weights_btn.set_label(self.weights_label())

    # --- layout --------------------------------------------------------------

    def schedule_layout(self, _event=None):
        # Configure fires many times while dragging; lay out once it settles.
        if self.pending_layout:
            self.root.after_cancel(self.pending_layout)
        self.pending_layout = self.root.after(60, self.layout)

    def layout(self):
        """Place every item for the current window size and redraw the background."""
        self.pending_layout = None
        c, M, pad = self.canvas, self.M, self.pad
        W, H = c.winfo_width(), c.winfo_height()
        if W < 2 or H < 2:
            return
        top = (M, M, W - M, M + self.top_h)
        status = (M, H - M - self.status_h, W - M, H - M)
        side = (M, top[3] + M, M + self.side_w, status[1] - M)
        self.image_area = (side[2] + M, top[3] + M, W - M, status[1] - M)

        # Top bar: open button and path from the left; save, port and theme from the right.
        cy = (top[1] + top[3]) / 2
        by = cy - self.btn_h / 2
        self.open_btn.place(top[0] + pad, by)
        save_x = top[2] - pad - self.save_btn.size[0]
        self.save_btn.place(save_x, by)
        entry_right = save_x - pad
        c.coords(self.port_win, entry_right, cy)
        label_right = entry_right - self.port_entry.winfo_reqwidth() - self.gap
        c.coords(self.port_label, label_right, cy)
        theme_x = label_right - self.font.measure("Port:") - 2 * pad - self.theme_btn.size[0]
        self.theme_btn.place(theme_x, by)
        path_x = top[0] + 2 * pad + self.open_btn.size[0]
        c.coords(self.path_text, path_x, cy)
        c.itemconfigure(self.path_text, text=self.clip(self.font, self.path_full, theme_x - pad - path_x))

        self.layout_side(side[0] + pad, side[1] + pad)

        c.coords(self.status_text, status[0] + pad, (status[1] + status[3]) / 2)
        self.status_width = status[2] - status[0] - 2 * pad
        self.show_status()

        frames = self.layout_images()
        self.bg_photo = themes.render_background(self.theme, (W, H), [top, side, status], frames, self.S)
        c.itemconfigure(self.bg_item, image=self.bg_photo)

    def layout_side(self, x, y):
        """Place the side column's controls from (x, y); return the y below the last one."""
        c, S = self.canvas, self.S
        c.coords(self.transform_title, x, y)
        y += self.heading.metrics("linespace") + self.gap
        half = (self.side_inner - self.gap) // 2
        for title, row in self.button_groups:
            if title:
                y += round(4 * S)
                c.coords(title, x, y)
                y += self.bold.metrics("linespace") + self.gap
            for i, b in enumerate(row):
                b.place(x + (i % 2) * (half + self.gap), y + (i // 2) * (self.btn_h + self.gap))
            y += (len(row) + 1) // 2 * (self.btn_h + self.gap)
        for title, checks in self.check_groups:
            y += round(10 * S)
            c.coords(title, x, y)
            y += self.heading.metrics("linespace") + self.gap
            for check in checks:
                check.place(x, y)
                y += check.box + self.gap
        y += round(8 * S)
        c.coords(self.thresh_label, x, y)
        c.coords(self.thresh_value, x + self.side_inner, y)
        y += self.font.metrics("linespace") + self.gap
        self.slider.place(x, y + self.slider.knob / 2)
        y += self.slider.knob + round(14 * S)
        self.weights_btn.place(x, y)
        y += self.btn_h + self.gap
        for label, slider, value in self.weight_rows:
            cy = y + slider.knob / 2
            c.coords(label, x, cy)
            slider.place(x + self.chan_w + self.gap, cy)
            c.coords(value, x + self.side_inner, cy)
            y += slider.knob + self.gap
        self.progress_geometry = {}
        for phase, label in (("send", "Sending"), ("receive", "Receiving")):
            y += self.gap
            row = self.progress_rows[phase]
            c.coords(row["label"], x, y)
            c.coords(row["value"], x + self.side_inner, y)
            y += self.font.metrics("linespace") + self.gap
            bar_h = max(6, round(10 * S))
            self.progress_geometry[phase] = (x, y, self.side_inner, bar_h)
            c.coords(row["track"], x, y, x + self.side_inner, y + bar_h)
            self.draw_progress(phase)
            y += bar_h + self.gap
        return y - self.gap

    def draw_progress(self, phase):
        completed, total = self.progress[phase]
        x, y, width, height = self.progress_geometry[phase]
        row = self.progress_rows[phase]
        fraction = completed / total
        self.canvas.coords(row["fill"], x, y, x + width * fraction, y + height)
        self.canvas.itemconfigure(row["value"], text=f"{fraction * 100:.1f}%")

    def update_progress(self, phase, completed, total):
        self.progress[phase] = (completed, total)
        self.draw_progress(phase)

    def layout_images(self):
        """Size both images to the largest that fit side by side; return their frame rectangles."""
        if self.image_area is None:
            return []
        c, M, b = self.canvas, self.M, self.rim
        x0, y0, x1, y1 = self.image_area
        title_h = self.heading.metrics("linespace") + round(4 * self.S)
        ref_w, ref_h = self.input_img.size if self.input_img else PLACEHOLDER

        col_w = (x1 - x0 - M) / 2
        factor = max(0.0, min((col_w - 2 * b) / ref_w, (y1 - y0 - title_h - 2 * b) / ref_h))
        iw, ih = max(1, int(ref_w * factor)), max(1, int(ref_h * factor))
        top_y = y0 + (y1 - y0 - (title_h + ih + 2 * b)) / 2

        frames = []
        for i, (name, img) in enumerate([("Input", self.input_img), ("Output", self.output_img)]):
            box = self.boxes[name]
            fx = int(x0 + i * (col_w + M) + col_w / 2 - iw / 2 - b)
            fy = int(top_y + title_h)
            frames.append((fx, fy, fx + iw + 2 * b, fy + ih + 2 * b))
            box["title"].place(fx + round(4 * self.S), fy - round(2 * self.S))
            c.coords(box["hint"], fx + b + iw / 2, fy + b + ih / 2)
            c.coords(box["item"], fx + b, fy + b)
            if img is None:
                box["photo"] = None
                c.itemconfigure(box["item"], image="")
                c.itemconfigure(box["hint"], state="normal")
            else:
                # Nearest neighbour when enlarging shows the board's real pixels.
                resample = Image.NEAREST if iw >= img.width else Image.LANCZOS
                box["photo"] = ImageTk.PhotoImage(img.resize((iw, ih), resample))
                c.itemconfigure(box["item"], image=box["photo"])
                c.itemconfigure(box["hint"], state="hidden")
        return frames

    @staticmethod
    def clip(font, text, width):
        """Shorten text with an ellipsis to fit width pixels."""
        if font.measure(text) <= width:
            return text
        while text and font.measure(text + "…") > width:
            text = text[:-1]
        return text + "…"

    def show_status(self):
        self.canvas.itemconfigure(self.status_text,
                                  text=self.clip(self.font, self.status_var.get(), self.status_width))

    # --- actions -------------------------------------------------------------

    def open_image(self):
        path = filedialog.askopenfilename(
            title="Choose an input image",
            filetypes=[("Images", "*.png *.jpg *.jpeg *.bmp *.gif *.tif *.tiff *.ppm"), ("All files", "*")])
        if not path:
            return
        try:
            img = Image.open(path).convert("RGB")
        except OSError as e:
            self.status_var.set(f"Cannot open image: {e}")
            return
        note = ""
        if img.width > hip.MAX_W or img.height > hip.MAX_H:
            orig = img.size
            img.thumbnail((hip.MAX_W, hip.MAX_H))
            note = f" (scaled down from {orig[0]}x{orig[1]})"
        self.input_img = img
        self.output_img = None      # the old output belongs to the old input
        self.save_btn.set_enabled(False)
        self.path_full = Path(path).name
        self.layout()               # frame shapes follow the new image
        self.status_var.set(f"Loaded {img.width}x{img.height}{note}. Pick a transform.")

    def save_output(self):
        if self.output_img is None:
            return
        path = filedialog.asksaveasfilename(title="Save output image", defaultextension=".png",
                                            filetypes=[("PNG", "*.png"), ("All files", "*")])
        if path:
            try:
                self.output_img.save(path)
                self.status_var.set(f"Saved {path}")
            except (OSError, ValueError) as e:
                self.status_var.set(f"Cannot save: {e}")

    def build_cfg(self, **ops):
        """The button's spatial stage with the point operations from the checkboxes."""
        return dict(hip.DEFAULT_CFG, pre_grey=self.pre_grey.get(), pre_thresh=self.pre_thresh.get(),
                    post_grey=self.post_grey.get(), post_thresh=self.post_thresh.get(),
                    threshold=self.threshold_var.get(), rgb=tuple(v.get() for v in self.weight_vars),
                    **ops)

    def run(self, name, **ops):
        if self.busy:
            return
        if self.input_img is None:
            self.status_var.set("Open an image first.")
            return
        cfg = self.build_cfg(**ops)
        for phase in ("send", "receive"):
            self.update_progress(phase, 0, 1)
        self.set_busy(True)
        self.status_var.set(f"{name}: sending to the board…")
        args = (name, cfg, self.input_img, self.port_var.get().strip())
        threading.Thread(target=self.worker, args=args, daemon=True).start()

    def worker(self, name, cfg, img, port):
        """Runs off the Tk thread; reports back through self.results."""
        try:
            with serial.Serial(port, hip.BAUD, timeout=0.2) as ser:
                time.sleep(0.5)
                hip.command(ser, "ping", [0x01])
                progress = hip.periodic_progress(
                    lambda phase, completed, total: self.results.put(
                        ("progress", phase, completed, total)))
                result, times = hip.transform(ser, img, cfg, progress)
            self.results.put(("ok", name, (img, result), times))
        except serial.SerialException as e:
            self.results.put(("error", name, f"serial port: {e}", None))
        except hip.HipError as e:
            self.results.put(("error", name, f"board error: {e}", None))
        except Exception as e:  # keep the GUI usable after an unexpected failure
            self.results.put(("error", name, repr(e), None))

    def poll_results(self):
        try:
            while True:
                kind, name, payload, times = self.results.get_nowait()
                if kind == "progress":
                    self.update_progress(name, payload, times)
                    continue
                if kind == "ok":
                    source, result = payload
                    if source is self.input_img:    # ignore a result for an image since replaced
                        self.output_img = result
                        self.save_btn.set_enabled(True)
                        self.layout_images()        # same frames, so no background redraw
                    self.status_var.set("{}: upload {:.2f} s | process {:.2f} s | download {:.2f} s"
                                        .format(name, *times))
                else:
                    self.status_var.set(f"{name} failed: {payload}")
                self.set_busy(False)
        except queue.Empty:
            pass
        self.root.after(100, self.poll_results)

    def set_busy(self, busy):
        self.busy = busy
        for b in self.buttons:
            b.set_enabled(not busy)
        self.canvas.configure(cursor="watch" if busy else "")


def main():
    root = tk.Tk()
    TransformApp(root)
    root.mainloop()


if __name__ == "__main__":
    main()
