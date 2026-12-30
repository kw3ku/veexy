# Veexy

A small Mac app that trims video clips and joins them into one longer video, with a live preview.

Everything runs on your Mac using Apple's built-in video frameworks. There is nothing to install besides the app, no account, and no upload.

## What it does

- **Join**: add any number of videos and drag them into order.
- **Trim**: keep only the part of each clip you want. Original files are never changed.
- **Transitions**: straight cut, crossfade, fade through black, or slide, lasting 0.5 to 2 seconds. Use one for the whole video, or choose a different one for any cut. Sound fades with the picture.
- **Clip volume**: turn any clip down, or mute it.
- **Undo and redo**: step back through your changes, even after New Project.
- **Fade in and out**: optionally fade from black at the very start and to black at the very end.
- **Music**: lay one audio file under the whole video, with a volume control. It repeats if it is shorter than the video and fades out at the end. Clip sound can be kept or turned off.
- **Live preview**: play the joined result, with trims and transitions, before exporting. Click or drag on the timeline to jump around.
- **Mixed shapes**: landscape, portrait and square clips can be combined. Each clip either fits the chosen output shape (black bars) or fills it (edges cropped).
- **Projects**: the window is restored as you left it the next time you open the app. Projects can also be saved to a file and reopened (File > Save Project). A project file records file locations and choices; it does not copy the videos.
- **Export**: one MP4, in the first clip's shape, 1080p landscape, 1080p portrait, or square.

## How to use

### 1. Add your videos

Click **Add videos…**, or drag video files from Finder onto the clip list.

![Three video files being dropped onto the clip list](docs/images/step-1-add.svg)

### 2. Put them in order and trim

Drag a row up or down to change the order. Click the scissors on a row to keep only part of that clip: set where it starts and where it ends, then click **Done**. **Play selection** plays just the part you keep, with a timer. The same window sets how loud the clip is. Your original file is not changed.

![A clip list with a reorder arrow, and a trim bar with start and end handles](docs/images/step-2-order-trim.svg)

### 3. Choose how it looks and sounds

- **Transition**: what happens between clips. Straight cut, crossfade, fade through black, or slide. To change just one cut, click the label between two clips in the list.
- **Shape**: wide, tall or square. Clips of a different shape either fit (black bars) or fill (edges cropped).
- **Music**: click **Add music…**, or drop a file on the Music row, to play one song under the whole video. A video such as an MP4 works too: only its sound is used. Untick **Keep clip sound** to hear only the music.

![Three cards: transition, shape and music](docs/images/step-3-style.svg)

### 4. Preview

Press **Space** to play the joined video. Click or drag on the coloured strip to jump to any point. Anything you change shows up in the preview straight away.

![A video player above a strip showing three clips and a playhead](docs/images/step-4-preview.svg)

### 5. Join

Click **Join videos**, choose a name and a place to save, and wait for the progress bar. You get one MP4.

![Three clips going through the Join videos button and coming out as one file](docs/images/step-5-join.svg)

## FAQ

**Is it free?**
Yes. Veexy is free and open source under the MIT license.

**Are my videos uploaded anywhere?**
No. Everything happens on your Mac, and there is no account. Veexy works without the internet.

**Does Veexy add a watermark?**
No. After your first saved video, Veexy asks once whether you would like your videos to end with a one-second "Made with Veexy" card. It is off unless you say yes, and you can change it any time with **Ending** in the options. Nothing is ever placed over your video.

**Does Veexy contact any server?**
Yes, veexy.app, for two small things. Neither has anything to do with your videos, and neither carries an ID.

- **Update check.** When you are online, Veexy asks once a day whether a newer version is out. The request carries the Veexy version, the macOS version, and four yes/no marks: whether it is this Mac's first check today, this week, this month, and ever. That lets us count how many Macs use Veexy.
- **Anonymous counts.** When you save a video, answer "Was that easy?", answer the "Made with Veexy" question, try the sample clips, or click "Buy us a coffee", Veexy sends the name of that action and the Veexy version. That tells us whether Veexy is working for people.

The server does not store IP addresses. To turn both off, untick **Veexy > Check for Updates and Send Anonymous Counts**. The code is in `Veexy.swift` under `Updates` and `Counts`.

**Does it change my original videos?**
No. Trimming only marks which part to use. The joined video is saved as a new file.

**Which video files can I use?**
Most MP4, MOV and M4V files. As a rule, if QuickTime Player can open the file, Veexy can use it.

**Can I mix tall and wide videos?**
Yes. Pick the shape of the final video, then choose **Fit** to see each whole clip with black bars, or **Fill** to zoom in and crop the edges.

**Why is the joined video a little shorter than my clips added together?**
With crossfade and slide, the end of one clip plays over the start of the next, so each transition takes its length off the total. Straight cuts and fade through black do not shorten anything.

**Which music files can I use?**
MP3, M4A, WAV and AAC files. You can also pick a video file to use its sound. If the song is shorter than the video it starts again, and it always fades out at the end.

**I closed the app. Is my work gone?**
No. Veexy reopens with your clips, order, trims and settings as you left them. To keep several videos in progress, use **File > Save Project** and **File > Open Project**.

**I opened a project and a clip is missing. Why?**
A project remembers where each video file is; it does not copy the videos. If a file was moved, renamed, or is on a disk that is not connected, Veexy says it is missing but keeps its place in the project. Put the file back and open the project again, or add it from its new location and click **Forget**.

**Why does joining take a while?**
The app builds a new video file from scratch so that trims, transitions and mixed shapes all come out clean. Longer videos take longer.

**Is there a download, or do I have to build it?**
Yes. Get `Veexy.zip` from the [latest release](https://github.com/kw3ku/veexy/releases/latest), open it, and drag Veexy into Applications. It runs on Intel and Apple silicon Macs with macOS 13 or later. You can also build it yourself (see Build below).

**Does it work on Windows, iPhone or Android?**
No. Veexy is a Mac app.

**Can I use any song?**
Use music you made or have the right to use. Social media sites can mute or remove videos that contain other people's music.

## Requirements

- macOS 13 or later
- To build: the Xcode Command Line Tools (`xcode-select --install`)

## Build

```sh
git clone https://github.com/kw3ku/veexy.git
cd veexy
./build.sh            # builds Veexy.app in this folder
./build.sh --install  # also copies it into /Applications
```

The app is a single Swift file, `Veexy.swift`, compiled with `swiftc`. There is no Xcode project and there are no dependencies.

The build signs the app with the first code-signing certificate in your keychain, or ad hoc if you have none. An ad hoc build runs fine on the Mac that built it.

## How it works

Clips are placed on two alternating tracks of an `AVMutableComposition`, so neighbouring clips can overlap during a transition. An `AVMutableVideoComposition` describes what is on screen at each moment (fit, fade, slide), and an `AVMutableAudioMix` fades the sound. The same composition drives both the live preview (`AVPlayer`) and the export (`AVAssetExportSession`), so what you preview is what you get.

## Limitations

- No titles or speed changes.
- Moving or renaming a video file after adding it breaks the link from a saved project.
- Export always re-encodes, so joining takes time on long videos.

## Tests

```sh
./tests/run.sh
```

This builds the app, joins small generated videos with it, and checks the length, colours and loudness of the results. It takes about a minute, and windows may open and close while it runs. Your saved session is not touched.

## Regenerating the icon

```sh
swift make_icon.swift icon.png
```

Then convert `icon.png` to `AppIcon.icns` with `sips` and `iconutil`.

## Support Veexy

Veexy is free. If it saved you time, you can [buy us a coffee](https://veexy.app/coffee.html), or choose **Help > Buy Us a Coffee** in the app.

## Feedback

Tell us what went wrong or what you would like Veexy to do: choose **Help > Send Feedback…** in the app, email hello@veexy.app, or [open an issue](https://github.com/kw3ku/veexy/issues/new).

## License

MIT. See [LICENSE](LICENSE).
