# AI Models dashboard

A small panel in my desktop's top bar that starts and stops the AI models I run on my own laptop. It shows which ones are running, how much GPU memory each one needs, and how much is free, so I can tell what will fit before I start something.

![The AI Models dropdown, listing each model with its port, memory need, speed and a Start button](preview.png)

## Why I built it

I run several local models (chat models through llama.cpp, image models through ComfyUI) plus a Discord bot on one laptop with 52 GB of shared GPU memory. Before this, I had to remember which systemd service ran which model, check memory by hand, and guess whether two models would fit at once. I built this with an AI coding assistant: I decided what it needed to show and how it should behave, and tested it daily. Now it's one click, and the panel tells me if something won't fit.

## What it does

- Lists every model with its port, memory need and last measured speed (tokens per second).
- Start and stop buttons for each one.
- Shows total GPU memory used and free at the top.
- Shows each model as **on**, **loading**, **sleeping** (server up, model unloaded until the next request) or **off**.
- Remembers the most memory each model has actually used, so the "needs" number is real after the first run. Before that it estimates from the model's file sizes.
- Reads the speed of the last reply from the llama-server log.
- The bar button shows the short name of whatever is loaded, like `35B`, and the tooltip lists everything running.

## How it works

- `models.sh` does all the work. It's a Bash script that the panel calls every few seconds. It returns JSON with each model's state, memory and speed, and handles `start` and `stop`.
- Chat models run as systemd user services, so starting one is just `systemctl --user start <unit>`. All units are checked with a single `systemctl show` call to keep it light.
- GPU memory per process comes from `/proc/<pid>/fdinfo` (DRM) or the ROCm KFD counters in `/sys`, whichever is larger.
- ComfyUI serves both image models, so the script reads ComfyUI's log to tell which one is loaded.
- `Panel.qml` is the bar widget and dropdown, written in QML for the Omarchy shell (Quickshell).

## Running it

Built for [Omarchy](https://omarchy.org/) on an AMD GPU. You'll need `bash`, `curl`, `systemd` and models already set up as `systemd --user` services (I use `llama-server`).

1. Copy the folder to `~/.config/omarchy/plugins/p.aimodels/`.
2. Edit the `MODELS` list at the top of `models.sh` for your own models. Each line is `id|name|short name|kind|service or script|port`.
3. Add the **AI Models** widget to your bar in Omarchy's bar settings.

To test the script by itself:

```
./models.sh status        # prints JSON for every model
./models.sh start 9b
./models.sh stop 9b
```

---

Built with help from an AI coding assistant.
