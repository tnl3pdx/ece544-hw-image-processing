#!/usr/bin/env python3
"""transform_gui.py: GUI front end for transform.py

Pick an input image, set the point operations, then press a transform
button. The image is sent to the FPGA, processed, read back and shown
next to the input.

Needs Tkinter (on Arch: pacman -S tk), Pillow and pyserial. Run it from
the sw folder so it can import transform.py:
    python transform_gui.py
"""
import queue
import threading
import time
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, ttk

import serial
from PIL import Image, ImageTk

import transform as hip

DEFAULT_PORT = "/dev/ttyUSB1"
BOX_PAD = 4                     # space around each image box
PLACEHOLDER = (640, 480)        # box shape before an image is loaded


class ImageBox:
    """A titled box whose canvas is sized to exactly the scaled image."""

    BACKGROUND = "#282828"      # only seen before the box has an image

    def __init__(self, parent, title, column):
        self.frame = ttk.LabelFrame(parent, text=title, padding=4)
        # Not sticky: the frame shrinks to the canvas and sits centred in its cell.
        self.frame.grid(row=0, column=column, padx=BOX_PAD, pady=BOX_PAD)
        # Start wider than the title so chrome() measures only border and padding.
        self.canvas = tk.Canvas(self.frame, width=200, height=150, background=self.BACKGROUND,
                                highlightthickness=0, borderwidth=0)
        self.canvas.pack()
        self.photo = None       # keep the PhotoImage alive while it is shown

    def chrome(self):
        """Width and height the frame adds around its canvas (border, padding, title)."""
        return (self.frame.winfo_reqwidth() - self.canvas.winfo_reqwidth(),
                self.frame.winfo_reqheight() - self.canvas.winfo_reqheight())

    def show(self, img, size):
        """Resize the canvas to size and draw img (or leave it blank) filling it."""
        self.canvas.configure(width=size[0], height=size[1])
        self.canvas.delete("all")
        self.photo = None
        if img is None:
            return
        # Nearest neighbour when enlarging shows the board's real pixels.
        resample = Image.NEAREST if size[0] >= img.width else Image.LANCZOS
        self.photo = ImageTk.PhotoImage(img.resize(size, resample))
        self.canvas.create_image(0, 0, image=self.photo, anchor="nw")


class TransformApp:
    def __init__(self, root):
        self.root = root
        self.input_img = None       # PIL image sent to the board
        self.output_img = None      # last PIL image read back
        self.results = queue.Queue()
        self.busy = False
        self.pending_layout = None
        self.box_chrome = None

        root.title("FPGA Image Transform")

        # Top bar: file selector, port, save.
        top = ttk.Frame(root, padding=6)
        top.grid(row=0, column=0, columnspan=2, sticky="ew")
        ttk.Button(top, text="Open image…", command=self.open_image).pack(side="left")
        self.path_var = tk.StringVar(value="No image selected")
        ttk.Label(top, textvariable=self.path_var, width=50).pack(side="left", padx=8)
        ttk.Label(top, text="Port:").pack(side="left")
        self.port_var = tk.StringVar(value=DEFAULT_PORT)
        ttk.Entry(top, textvariable=self.port_var, width=14).pack(side="left", padx=(2, 8))
        self.save_btn = ttk.Button(top, text="Save output…", command=self.save_output, state="disabled")
        self.save_btn.pack(side="left")

        # Side column: transform buttons, then the point operations they all use.
        side = ttk.Frame(root, padding=6)
        side.grid(row=1, column=0, sticky="ns")
        bold = ("TkDefaultFont", 9, "bold")
        self.buttons = []

        def add_button(text, **ops):
            b = ttk.Button(side, text=text, command=lambda: self.run(text, **ops))
            b.pack(fill="x", pady=1)
            self.buttons.append(b)

        ttk.Label(side, text="Transform", font=bold).pack(anchor="w")
        # The post stage and convolution are mutually exclusive in hardware, so
        # the post operations are transforms of their own.
        add_button("Passthrough")
        add_button("Greyscale", post_grey=True)
        add_button("Threshold", post_thresh=True)
        add_button("Sobel", spatial=1)
        for name, (kernel, scale) in hip.KERNEL_PRESETS.items():
            if name != "identity":
                add_button(name.capitalize(), spatial=2, kernel=kernel, scale=scale)

        ttk.Separator(side).pack(fill="x", pady=6)
        ttk.Label(side, text="Before the transform", font=bold).pack(anchor="w")
        self.pre_grey = tk.BooleanVar(value=False)
        self.pre_thresh = tk.BooleanVar(value=False)
        ttk.Checkbutton(side, text="Greyscale", variable=self.pre_grey).pack(anchor="w")
        ttk.Checkbutton(side, text="Threshold", variable=self.pre_thresh).pack(anchor="w")

        ttk.Label(side, text="Threshold:").pack(anchor="w", pady=(6, 0))
        self.threshold_var = tk.IntVar(value=hip.DEFAULT_CFG["threshold"])
        ttk.Scale(side, from_=0, to=255, variable=self.threshold_var,
                  command=lambda v: self.threshold_var.set(round(float(v)))).pack(fill="x")
        ttk.Label(side, textvariable=self.threshold_var).pack(anchor="e")

        # Image area. Its size comes from the window, never from the images
        # (grid_propagate off), so resizing the boxes cannot resize the window.
        self.images = ttk.Frame(root, width=1000, height=420)
        self.images.grid(row=1, column=1, sticky="nsew")
        self.images.grid_propagate(False)
        self.images.columnconfigure((0, 1), weight=1, uniform="box")
        self.images.rowconfigure(0, weight=1)
        self.in_box = ImageBox(self.images, "Input", 0)
        self.out_box = ImageBox(self.images, "Output", 1)
        self.images.bind("<Configure>", self.schedule_layout)

        # Status bar.
        self.status_var = tk.StringVar(value="Open an image to start.")
        status = ttk.Label(root, textvariable=self.status_var, relief="sunken", anchor="w",
                           padding=(6, 2))
        status.grid(row=2, column=0, columnspan=2, sticky="ew")

        root.columnconfigure(1, weight=1)
        root.rowconfigure(1, weight=1)

        # Never shrink so far that the side column's controls are cut off.
        root.update_idletasks()
        root.minsize(top.winfo_reqwidth(),
                     top.winfo_reqheight() + side.winfo_reqheight() + status.winfo_reqheight())
        self.root.after(100, self.poll_results)

    # --- image layout ------------------------------------------------------

    def schedule_layout(self, _event=None):
        # Configure fires many times while dragging; lay out once it settles.
        if self.pending_layout:
            self.root.after_cancel(self.pending_layout)
        self.pending_layout = self.root.after(50, self.layout_images)

    def layout_images(self):
        """Size both boxes to the largest image that fits two side by side."""
        self.pending_layout = None
        if self.box_chrome is None:
            self.root.update_idletasks()
            self.box_chrome = self.in_box.chrome()
        chrome_w, chrome_h = self.box_chrome
        ref_w, ref_h = self.input_img.size if self.input_img else PLACEHOLDER

        avail_w = self.images.winfo_width() / 2 - 2 * BOX_PAD - chrome_w
        avail_h = self.images.winfo_height() - 2 * BOX_PAD - chrome_h
        factor = max(0.0, min(avail_w / ref_w, avail_h / ref_h))
        size = (max(1, int(ref_w * factor)), max(1, int(ref_h * factor)))

        self.in_box.show(self.input_img, size)
        self.out_box.show(self.output_img, size)

    # --- actions -----------------------------------------------------------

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
        self.save_btn.configure(state="disabled")
        self.path_var.set(Path(path).name)
        self.layout_images()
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
        """The button's own operations on top of the pre-stage checkboxes."""
        return dict(hip.DEFAULT_CFG, pre_grey=self.pre_grey.get(), pre_thresh=self.pre_thresh.get(),
                    threshold=self.threshold_var.get(), **ops)

    def run(self, name, **ops):
        if self.busy:
            return
        if self.input_img is None:
            self.status_var.set("Open an image first.")
            return
        cfg = self.build_cfg(**ops)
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
                result, times = hip.transform(ser, img, cfg)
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
                if kind == "ok":
                    source, result = payload
                    if source is self.input_img:    # ignore a result for an image since replaced
                        self.output_img = result
                        self.save_btn.configure(state="normal")
                        self.layout_images()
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
        state = "disabled" if busy else "normal"
        for b in self.buttons:
            b.configure(state=state)
        self.root.configure(cursor="watch" if busy else "")


def main():
    root = tk.Tk()
    TransformApp(root)
    root.mainloop()


if __name__ == "__main__":
    main()
