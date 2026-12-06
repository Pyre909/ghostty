Ghostty for Windows, unofficial build

This is a build of the fork at https://github.com/Pyre909/ghostty. The
Ghostty project did not make, review or sign it. LICENSE.txt is
Ghostty's license; THIRD-PARTY-NOTICES.txt lists the other software in
this package and its licenses.

It comes as a zip and as an installer, which hold the same files.


Portable zip
------------

Unzip anywhere and run bin\ghostty.exe. Nothing is installed.


Installer
---------

The .msi installs Ghostty for the current user only, in

    %LOCALAPPDATA%\Programs\Ghostty

and needs no administrator rights. It adds Ghostty to the Start menu
and the bin folder to the user's PATH, which command prompts opened
afterwards see. It is not signed, so Windows may warn that its
publisher is unknown.

It also adds New Ghostty Tab Here and New Ghostty Window Here to
Explorer's menu for a folder, the inside of one and a drive: a tab or
window of the running Ghostty, or a new Ghostty, starting in that
folder. They are offered for one selected item only. Windows 11
lists them under "Show more options".

An installer of the same or a newer version replaces the installed
Ghostty, and one of an older version is refused. Only a version's first
three numbers count, so 1.4.1-dev and 1.4.1 replace each other. Remove
Ghostty under Settings > Apps > Installed apps. That leaves what
Ghostty wrote in %LOCALAPPDATA%\ghostty: the configuration and the
crash dumps.

The installer never closes Ghostty. Where it can ask, as after a
double click, and Ghostty is open, it names Ghostty and asks for it to
be closed first: close Ghostty, then choose Retry. Where it does not
ask (msiexec /qn or /passive, and the x64 build on Arm64 Windows), it
installs or removes around the open Ghostty, which goes on as the
version it was until it is closed.


Configuration
-------------

Ghostty reads its settings from one text file,

    %LOCALAPPDATA%\ghostty\config.ghostty

or ghostty\config.ghostty under XDG_CONFIG_HOME when that variable is
set. When there is none, Ghostty writes one on its first start, with
every line commented out. Ctrl+, opens the file in the program that
opens its type, or the one that opens text files, and Ctrl+Shift+,
reads it again. ghostty +edit-config does not work on Windows.

    ghostty +show-config --default --docs   every setting, explained
    ghostty +list-keybinds --default        the default keys
    ghostty +list-themes                    the themes that come with it

(From the zip's folder, bin\ghostty.) A theme of one's own goes in a
themes folder beside config.ghostty: %LOCALAPPDATA%\ghostty\themes, or
ghostty\themes under XDG_CONFIG_HOME when that is set. Those that come
with Ghostty are in share\ghostty\themes, beside bin.


Shell
-----

A new terminal runs cmd.exe in the user's profile folder. The command
setting names another program, and working-directory another folder:

    command = pwsh.exe -NoLogo
    command = "C:\Program Files\Git\bin\bash.exe" --login -i
    command = wsl.exe ~

Ghostty starts the program itself, not through a shell, and splits the
line as Windows splits a command line: double quotes keep a path with
spaces together.

Shell integration (marks for each prompt, the working directory for
new tabs and splits) is set up without any change to the shell's own
files for cmd.exe, PowerShell (pwsh and powershell), and Git's and
MSYS2's bash. Name bash by its full path: plain bash is the one in the
Windows system folder, which starts WSL, and a shell inside WSL gets
none. nushell reports its prompts and folder itself, by its own
shell_integration settings, and Ghostty adds only its ssh and sudo
wrappers to it.


Keys, and quitting
------------------

A keybind line binds keys to an action, and the global: prefix makes
one work from any program, as a hotkey of the whole system:

    keybind = global:ctrl+shift+f9=new_window
    keybind = global:ctrl+alt+f9=toggle_quick_terminal

The quick terminal, a terminal that slides in from an edge of the
screen, has no default key: bind toggle_quick_terminal as above. A
global keybind takes its keys from every program while Ghostty runs.
Keys another program has registered cannot be taken, nor F12, and the
log says so. The log goes only to the standard error of ghostty.exe:
to read it, start Ghostty from a command prompt as

    bin\ghostty.exe 2> ghostty.log

(plain ghostty starts it through ghostty.com, which passes no output
on).

Ghostty quits when its last window is closed, as it has no icon in the
notification area to open another from. It stays, with no window,
only when quit-after-last-window-closed is false, as it is unless set,
and a global keybind for new_window or toggle_quick_terminal is in
effect.


Command line
------------

These reach the Ghostty that is running, from a command prompt, a
script or a shortcut:

    ghostty +new-window               a new window
    ghostty +new-tab                  a new tab
    ghostty +toggle-quick-terminal    shows or hides the quick terminal

The first two start Ghostty when none is running, start in the folder
they are run from, and take --working-directory, --title and -e
followed by a command. ghostty +help lists the other commands.


Updates
-------

Ghostty does not look for updates unless asked to. With

    auto-update = check

it looks shortly after it starts and then daily, and says when there
is a newer version; with download it also fetches the installer first.
It never installs by itself. The installer is offered only to a
Ghostty that was installed by one and was built with the key its
releases are signed with: any other, such as one from the zip, is
shown the release page instead, and downloads nothing. The
check_for_updates action, in the command palette, looks at once.


Default terminal
----------------

Ghostty can be the terminal Windows opens command prompts, PowerShell
and other console programs in, as Windows Terminal can. It needs
Windows Terminal 1.22 or later installed, whose console server passes
each console on to Ghostty. In a command prompt:

    ghostty +default-terminal            says whether Ghostty is the default
    ghostty +default-terminal --enable   makes Ghostty the default
    ghostty +default-terminal --disable  puts the previous default back

The command palette offers the same. Each console opens as a window
of the running Ghostty, or of a Ghostty started for it, and closing
its window ends the program in it. Consoles started as administrator
still open in the console host.

--disable puts back what was the default before --enable, unless
another terminal has been chosen since under Settings > System > For
developers > Terminal, which it then leaves. The setting is for the
current user only.

--enable names the ghostty.exe it was run from: after moving the
zip's folder, run it again from there. The installer names the
installed one, and keeps naming it through upgrades. Uninstalling
removes what names it: run --disable first to have the previous
default back, or Windows opens consoles in the console host until
another is chosen in Settings.


Crash dumps
-----------

When Ghostty crashes, it writes a minidump before it ends, to

    %LOCALAPPDATA%\ghostty\crash

or to ghostty\crash under XDG_STATE_HOME when that variable is set. The
files are named ghostty-<date>-<time>-<process id>.dmp, in UTC, and
Ghostty keeps the newest 10 when it starts. In a command prompt,
ghostty +crash-report lists them (from the zip's folder, where bin is
not on the PATH, bin\ghostty +crash-report).

A minidump holds the threads' stacks, the loaded modules and the open
handles, not the heap, where the screen and the scrollback are kept
(a stack can still hold a little of the text being worked on). Its
comment names Ghostty's version, the thread that crashed and, for a
panic, the panic's message. To write full dumps instead, which hold all
of the process's memory and so whatever was on screen, set
GHOSTTY_CRASH_DUMP=full before starting Ghostty.

To read a dump with symbols, unzip the -pdb zip of the same version
into the same place as the zip, so that each .pdb file sits beside its
program (for an installed Ghostty, copy them into its bin folder), and
open the dump in WinDbg.

Some crashes end the process before Ghostty can write anything, such as
a fast fail when Windows finds the heap or the stack corrupted. Windows
Error Reporting can dump those, with a setting that is for the whole
machine: while the registry key LocalDumps exists, Windows writes a
minidump of every program that crashes, not only of Ghostty, and keeps
the newest 10 in the user's %LOCALAPPDATA%\CrashDumps unless the key
sets another folder or count. See first whether the machine has the
key, which another program's installer may have made:

    reg query "HKLM\SOFTWARE\Microsoft\Windows\Windows Error Reporting\LocalDumps"

If it has, crashes are dumped already. If the command reports an error
instead, this makes the key, from an administrator command prompt:

    reg add "HKLM\SOFTWARE\Microsoft\Windows\Windows Error Reporting\LocalDumps\ghostty.exe" /f

The ghostty.exe key under LocalDumps holds settings for Ghostty alone:
add /v DumpType /t REG_DWORD /d 2 to that command for full dumps of
Ghostty. See "Collecting User-Mode Dumps" in Microsoft's documentation
for the other settings.

To turn it off again, delete what was added. On a machine that had no
LocalDumps key, that is the whole key:

    reg delete "HKLM\SOFTWARE\Microsoft\Windows\Windows Error Reporting\LocalDumps" /f

On a machine that had one, leave it and delete only Ghostty's key:

    reg delete "HKLM\SOFTWARE\Microsoft\Windows\Windows Error Reporting\LocalDumps\ghostty.exe" /f
