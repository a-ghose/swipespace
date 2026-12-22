# SwipeSpace

SwipeSpace is a local SwiftUI app for reviewing large files on a Mac. Choose a
folder to see files of 50 MB or more, largest first. Drag a card left to move
the file to Finder Trash or right to keep it. Use the buttons to reveal a file
in Finder or undo the most recent move to Trash. For .mov files, use
**Preview video** to play and scrub through the clip before deciding.

**Suggested folders** checks Downloads, Desktop, Documents, Movies, Pictures,
and Music for files of at least 50 MB, then ranks each folder by the combined
size of those files. Choose **Review** to open a suggestion. After finishing a
folder, use **Find the next folder** to see fresh suggestions. The list skips
the current folder and folders you finished reviewing during this session. The
totals use file sizes, so the disk space you recover after emptying Trash can
differ.

SwipeSpace scans the selected folder and skips hidden files, symbolic links,
and package contents. It makes no network requests. Review your Trash in
Finder before emptying it to reclaim space.

## Build and run

Requirements are an Apple silicon Mac, macOS 14 or later, and Xcode Command
Line Tools. From the project folder, run:

```sh
./build.sh
open dist/SwipeSpace.app
```

The script signs the local build with an ad hoc signature. The project has no
third-party package dependencies.
