# Ghostty shell integration for PowerShell: pwsh 7 on any platform, and
# Windows PowerShell 5.1.
#
# Ghostty starts PowerShell with -NoExit -Command and a loader that reads
# this file as text and runs it in the global scope, after the user's
# profile (src/termio/shell_integration.zig). Reading it as text, rather
# than dot-sourcing it, keeps the execution policy out of the way. It can
# also be loaded by hand as the last thing in a profile (see ../README.md).
#
# It wraps the prompt function, and PSReadLine's PSConsoleHostReadLine when
# PSReadLine is loaded:
#
#   133;D;<code>  the exit status of the command accepted at the last prompt
#   133;A         the start of the prompt (redraw=0: PowerShell does not
#                 redraw its prompt on a resize; on Windows, where the
#                 console host redraws the screen then, redraw=1 while
#                 Ctrl+L redraws it: see below)
#   OSC 9;9/7     the working directory, when it changed: ConEmu's OSC 9;9
#                 on Windows, a kitty-shell-cwd OSC 7 elsewhere
#   133;B         the end of the prompt, with PSReadLine
#   133;I         the same without PSReadLine: input ends at the end of the
#                 line, as nothing marks where the output starts
#   133;C         the start of the output, once PSReadLine has accepted a
#                 command line and written its CR LF
#
# This script aims to be written so that it can't really fail: it runs
# under any strict mode or $ErrorActionPreference the profile sets, and a
# failure leaves the shell working with the user's own prompt.

# Only in a console, and only once.
if ($Host.Name -ne 'ConsoleHost' -or
    (Get-Variable -Name __GhosttyState -Scope Global -ErrorAction Ignore)) {
  return
}

# The setup runs in a child scope so that its variables and strict mode
# stay out of the user's global scope; what it keeps is the global state
# below and the global functions.
& {
  Set-StrictMode -Off
  $features = @("$env:GHOSTTY_SHELL_FEATURES" -split ',')
  $windows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT

  $s = @{
    # The user's prompt, run inside ours. PowerShell always defines one,
    # but a profile can remove it.
    Prompt = $function:prompt
    # PSReadLine's PSConsoleHostReadLine, or $null without PSReadLine.
    ReadLine = $null
    # Whether a command was accepted since the last prompt (PSReadLine),
    # and the last history id the prompt saw (without PSReadLine): -1
    # before the first prompt, which follows the line that loaded us
    # rather than a command.
    Running = $false
    HistoryId = -1
    # $LASTEXITCODE and the newest error record when the last command
    # started, to tell a native program's exit code from a cmdlet's error.
    ExitCode = $null
    Error = $null
    # The exit code of the last `ssh` the function below ran since the
    # last prompt, or $null.
    Ssh = $null
    # The last directory reported.
    Cwd = $null
    # The PromptText we last gave PSReadLine: '' before the first, $null
    # when the user set their own and we leave it alone.
    PromptText = $null
    Windows = $windows
    HostName = ''
    Title = $features -contains 'title'
    # DECSCUSR's bar at the prompt (5 blinks, 6 does not), or $null.
    Cursor = $null
    CursorSet = $false
  }
  if ($features -contains 'cursor:steady') {
    $s.Cursor = 6
  } elseif ($features -contains 'cursor:blink') {
    $s.Cursor = 5
  }
  if (-not $windows) {
    try {
      $s.HostName = [System.Net.Dns]::GetHostName() -replace '[\x00-\x1f\x7f]', ''
    } catch {}
  }
  # PSReadLine draws the prompt's last characters again, in its error
  # colour, while the input does not parse. Unless told which characters
  # with -PromptText, it works them out from the prompt, and with our
  # sequences in the prompt string it finds none: its PromptText stays
  # empty ('> ' without us) and the prompt no longer turns red. So we give
  # it the end of the user's own prompt on every prompt, until we find
  # PromptText is not what we last gave it: the user set their own,
  # before or after this.
  if (Test-Path Function:\PSConsoleHostReadLine) {
    $s.ReadLine = $function:PSConsoleHostReadLine
    $s.PromptText = ''
  }

  # GHOSTTY_BIN_DIR is on PATH when the shell starts (Exec); a profile
  # that sets PATH can drop it.
  if ($features -contains 'path' -and $env:GHOSTTY_BIN_DIR) {
    $sep = [IO.Path]::PathSeparator
    $parts = @("$env:PATH" -split [regex]::Escape($sep))
    $missing = if ($windows) {
      $parts -notcontains $env:GHOSTTY_BIN_DIR
    } else {
      $parts -cnotcontains $env:GHOSTTY_BIN_DIR
    }
    if ($missing) {
      if ($env:PATH) {
        $env:PATH = "$env:PATH$sep$env:GHOSTTY_BIN_DIR"
      } else {
        $env:PATH = $env:GHOSTTY_BIN_DIR
      }
    }
  }

  # Wrap `ssh` with `ghostty +ssh`, translating the shell-integration
  # feature flags into command options, as the other shells' scripts do.
  # A function comes before a program of the same name; `& (Get-Command
  # ssh -CommandType Application)` still reaches ssh itself, as does
  # `ssh.exe` on Windows.
  #
  # PowerShell does two things to a function's arguments that it does not
  # do to a program's, and the function undoes both from the source text
  # of its own call (the caller's position, or the line the call is on):
  #   - It takes the first `--` out. Left so, `ssh -- $h` would reach ssh
  #     as `ssh $h`, and an $h that starts with `-` would be an option of
  #     ssh's (-oProxyCommand runs a program here), which is what the
  #     `--` was written to prevent. The `--` is put back where it was.
  #   - It splits `-L8080:host:80` into `-L8080:` and `host:80`. They are
  #     joined again.
  # When the call has a `--` and the arguments can't be matched to the
  # source text (something splatted, or a call the function can't read
  # back whole), ssh is not run: the function says so and gives 2.
  #
  # What a function cannot do as the program does:
  #   - A function's caller sees `$?` true whatever the program's exit
  #     code was, so `&&` and `||` do not see a failure. $LASTEXITCODE
  #     is ssh's, and the prompt's 133;D reports it (see Ssh above).
  #   - Input piped to the function arrives as PowerShell's objects and
  #     is written to ssh as lines of text, and ssh's output then comes
  #     back through PowerShell too, so bytes are not kept as they were.
  #     It is passed on when PowerShell would pass it to the program:
  #     as it arrives in PowerShell 7, at its end in Windows PowerShell.
  # It is not an advanced function ([CmdletBinding()]): that would take
  # ssh's options, -v among them, for PowerShell's own.
  if (($features -contains 'ssh-env' -or $features -contains 'ssh-terminfo') -and
      $env:GHOSTTY_BIN_DIR) {
    function global:ssh {
      begin {
        $ghostty = Join-Path $env:GHOSTTY_BIN_DIR 'ghostty'
        $features = @("$env:GHOSTTY_SHELL_FEATURES" -split ',')
        $flags = @()
        if ($features -notcontains 'ssh-env') { $flags += '--forward-env=false' }
        if ($features -notcontains 'ssh-terminfo') { $flags += '--terminfo=false' }
        # Inside the script block below, $args would be that block's own.
        $rest = $args
        # The code to give without running ssh, and why.
        $stop = $null
        $why = $null
        $piped = $null

        try {
          # The call's own command in the source: by where it starts,
          # as its name may be an alias or a variable's value. The
          # caller's position is the whole statement, over all its
          # lines, unless an argument was itself a statement, `$(...)`,
          # and then the call's first line has to do.
          $line = $MyInvocation.ScriptLineNumber
          $col = $MyInvocation.OffsetInLine
          $sources = @()
          $pos = @(Get-PSCallStack)[1].Position
          if ($pos -and $pos.Text) {
            $sources += , @($pos.Text, $pos.StartLineNumber, $pos.StartColumnNumber, $false)
          }
          if ($MyInvocation.Line) { $sources += , @($MyInvocation.Line, $line, 1, $true) }
          $cmd = $null
          $partial = $false
          foreach ($src in $sources) {
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput(
              $src[0], [ref]$null, [ref]$errors)
            foreach ($c in $ast.FindAll(
                { param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true)) {
              $at = $c.Extent
              $atCol = $at.StartColumnNumber
              if ($at.StartLineNumber -eq 1) { $atCol += $src[2] - 1 }
              if (($src[1] + $at.StartLineNumber - 1) -eq $line -and $atCol -eq $col) {
                $cmd = $c
                break
              }
            }
            if ($cmd) {
              # One line of a call that goes on is not the whole call.
              $partial = $src[3] -and (@($errors).Count -gt 0 -or
                $src[0].TrimEnd() -match '[`|]$')
              break
            }
          }

          if ($cmd) {
            $elements = @($cmd.CommandElements)
            $marked = $false
            $matched = $true
            $out = New-Object System.Collections.Generic.List[object]
            $i = 0
            for ($k = 1; $k -lt $elements.Count; $k++) {
              $el = $elements[$k]
              if ($el -is [System.Management.Automation.Language.CommandParameterAst]) {
                # Only the first is taken out; later ones are arguments.
                if (-not $marked -and $el.Extent.Text -eq '--') {
                  $marked = $true
                  $out.Add('--')
                  continue
                }
                if ($el.Argument) {
                  if ($i + 1 -ge $rest.Count -or $rest[$i] -isnot [string] -or
                      $null -eq $rest[$i + 1] -or $rest[$i + 1] -is [array]) {
                    $matched = $false
                    break
                  }
                  $out.Add("$($rest[$i])$($rest[$i + 1])")
                  $i += 2
                  continue
                }
              } elseif ($el -is [System.Management.Automation.Language.VariableExpressionAst] -and
                  $el.Splatted) {
                $matched = $false
                break
              }
              if ($i -ge $rest.Count) {
                $matched = $false
                break
              }
              $out.Add($rest[$i])
              $i++
            }
            if ($matched -and $i -eq $rest.Count -and -not $partial) {
              $rest = $out.ToArray()
            } elseif ($partial -or @($elements | Where-Object {
                  $_ -is [System.Management.Automation.Language.CommandParameterAst] -and
                  $_.Extent.Text -eq '--' }).Count) {
              $stop = 2
              $why = 'ghostty: ssh was not run: the `--` of this command could not be ' +
                'put back where PowerShell took it out. Run ssh itself: ' +
                '& (Get-Command ssh -CommandType Application)'
            }
          }
        } catch {}

        if ($null -eq $stop -and $MyInvocation.ExpectingInput) {
          try {
            $piped = { & $ghostty +ssh @flags -- @rest }.GetSteppablePipeline()
            $piped.Begin($true)
          } catch [System.Management.Automation.CommandNotFoundException] {
            # As the shell's own code for a command it did not find.
            $piped = $null
            $stop = 127
            $why = "ghostty: ssh was not run: $($_.Exception.Message)"
          }
        }
      }
      process {
        if ($piped) { $piped.Process($_) }
      }
      end {
        if ($null -eq $stop) {
          try {
            if ($piped) {
              $piped.End()
            } else {
              # Not through a pipeline, so that ssh has the console.
              & $ghostty +ssh @flags -- @rest
            }
          } catch [System.Management.Automation.CommandNotFoundException] {
            $stop = 127
            $why = "ghostty: ssh was not run: $($_.Exception.Message)"
          }
        }
        # No program ran, so $LASTEXITCODE is some earlier one's.
        if ($null -ne $stop) { $global:LASTEXITCODE = $stop }
        $state = Get-Variable -Name __GhosttyState -Scope Global -ValueOnly -ErrorAction Ignore
        if ($state) {
          $state.Ssh = Get-Variable -Name LASTEXITCODE -Scope Global -ValueOnly -ErrorAction Ignore
        }
        if ($why) { Write-Error $why }
      }
    }
  }

  # Read-only, so that a profile's clean-up with Remove-Variable * leaves
  # it; what the hashtable holds still changes.
  Set-Variable -Name __GhosttyState -Value $s -Scope Global -Option ReadOnly

  function global:prompt {
    # Every statement changes $?, so it is read first. The prompt does not
    # set StrictMode -Off, which the user's prompt would inherit: what it
    # reads may be unset (LASTEXITCODE before any native program ran) and
    # is read so that strict mode allows it.
    $ok = $global:?
    $s = $global:__GhosttyState
    $code = Get-Variable -Name LASTEXITCODE -Scope Global -ValueOnly -ErrorAction Ignore
    $err = if ($global:Error.Count) { $global:Error[0] } else { $null }
    $e = [char]27
    $bel = [char]7
    $pre = ''

    try {
      $ran = $false
      if ($s.ReadLine) {
        $ran = $s.Running
      } else {
        $h = Get-History -Count 1
        $id = if ($h) { $h.Id } else { 0 }
        $ran = $s.HistoryId -ge 0 -and $id -ne $s.HistoryId
        $s.HistoryId = $id
      }
      $s.Running = $false
      $ssh = $s.Ssh
      $s.Ssh = $null
      if ($ran) {
        # $? is false after a failed cmdlet, a throw, or a native program
        # that exited non-zero. The last also sets $LASTEXITCODE, so that
        # is the code when the command changed it, or left no new error
        # record (a failed cmdlet leaves one, a native program does not).
        # A line that runs a failing program and then a failing cmdlet
        # therefore gives the program's code.
        $status = 0
        if (-not $ok) {
          $status = 1
          # Under $PSNativeCommandUseErrorActionPreference (pwsh 7.4) a
          # program's non-zero exit leaves a record too, which is not new
          # in that sense.
          $new = -not [object]::ReferenceEquals($err, $s.Error) -and -not (
            $err -is [System.Management.Automation.ErrorRecord] -and
            $err.Exception.GetType().FullName -eq 'System.Management.Automation.NativeCommandExitException')
          if ($code -is [int] -and $code -ne 0 -and ($code -ne $s.ExitCode -or -not $new)) {
            $status = $code
          }
        } elseif ($ssh -is [int] -and $ssh -ne 0) {
          # The ssh function leaves $? true after an ssh that failed. Its
          # code is the command's when ssh ran in the last statement of
          # the command line, where the program would have left $? false:
          # `ssh host false`, `$out = ssh host false`, `ssh host false |
          # Out-String`, not `ssh host false; echo done`. A script block
          # in that statement is not looked into: `& { ssh host false;
          # echo done }` is 0 for the program too.
          $h = Get-History -Count 1
          $statements = @()
          if ($h) {
            $ast = [System.Management.Automation.Language.Parser]::ParseInput(
              $h.CommandLine, [ref]$null, [ref]$null)
            $statements = @($ast.EndBlock.Statements)
          }
          if ($statements.Count -and @($statements[-1].FindAll({
                  param($a)
                  $a -is [System.Management.Automation.Language.CommandAst] -and
                  $a.GetCommandName() -eq 'ssh'
                }, $false)).Count) {
            $status = $ssh
          }
        }
        $pre += "$e]133;D;$status$bel"
      }

      # Remove-Module PSReadLine takes its PSConsoleHostReadLine away, and
      # the console host reads the next line itself; ours goes too.
      if ($s.ReadLine -and -not (Get-Module PSReadLine)) {
        Remove-Item Function:\PSConsoleHostReadLine -ErrorAction Ignore
        $s.ReadLine = $null
        $h = Get-History -Count 1
        if ($h) { $s.HistoryId = $h.Id }
      }

      # On Windows redraw= only says what the terminal's Clear does
      # (`clearErasesPrompt` in src/termio/Termio.zig). With 0 the prompt's
      # row moves to the top, and the PSReadLine of Windows PowerShell goes
      # on drawing the input at the row it was on. With 1 Clear erases the
      # prompt too and sends Ctrl+L, for PSReadLine's ClearScreen to draw
      # the prompt and the input again: so only while Ctrl+L is that.
      $redraw = 0
      if ($s.Windows -and $s.ReadLine) {
        foreach ($k in [Microsoft.PowerShell.PSConsoleReadLine]::GetKeyHandlers($true, $false)) {
          if ($k.Key -ceq 'Ctrl+l') {
            $redraw = [int]($k.Function -eq 'ClearScreen')
            break
          }
        }
      }

      # 133;A moves the cursor to a fresh line in the terminal, which
      # ConPTY on Windows would not know about. It never has to: PowerShell
      # ends an unfinished line before it runs the prompt.
      $pre += "$e]133;A;redraw=$redraw$bel"

      $loc = $ExecutionContext.SessionState.Path.CurrentLocation
      $fs = $loc.Provider.Name -eq 'FileSystem'
      if ($fs -and $loc.ProviderPath -cne $s.Cwd) {
        $s.Cwd = $loc.ProviderPath
        # A directory name holding ESC or BEL would end the sequence early
        # and start one of its own.
        $dir = $loc.ProviderPath -replace '[\x00-\x1f\x7f]', ''
        if ($s.Windows) {
          $pre += "$e]9;9;`"$dir`"$bel"
        } else {
          $pre += "$e]7;kitty-shell-cwd://$($s.HostName)$dir$bel"
        }
      }
      # Before the user's prompt, so that a title it sets wins.
      if ($s.Title) {
        $title = if ($fs) { $loc.ProviderPath } else { $loc.Path }
        $pre += "$e]2;$($title -replace '[\x00-\x1f\x7f]', '')$bel"
      }
      # Written now rather than returned: a prompt that writes with
      # Write-Host has written its text before it returns.
      $Host.UI.Write($pre)
    } catch {}

    # The user's prompt, with $? as it was. As the console host does, the
    # first object it returns is the prompt, and 'PS>' stands in for none,
    # or for no prompt function at all.
    $text = ''
    if ($s.Prompt) {
      try {
        if (-not $ok) { Write-Error 'ghostty: $? is false' -ErrorAction Ignore }
        $out = @(& $s.Prompt)
        if ($out.Count -and $null -ne $out[0]) { $text = $out[0].ToString() }
      } catch {}
    }
    if ($text -eq '') { $text = 'PS>' }

    $end = "$e]133;I$bel"
    try {
      if ($s.ReadLine) {
        $end = "$e]133;B$bel"
        $opt = Get-PSReadLineOption
        if ($null -ne $s.PromptText) {
          if ((@($opt.PromptText) -join "`n") -cne $s.PromptText) {
            # The user set their own since: leave it to them.
            $s.PromptText = $null
          } else {
            # The visible end of the prompt's last line: its last
            # character that is not white space (a surrogate pair is one
            # character), and the white space after it.
            $plain = $text -replace '\x1b\[[\x30-\x3f]*[\x20-\x2f]*[\x40-\x7e]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b.', ''
            $last = @($plain -split '\r?\n')[-1]
            if ($last -match '(?:[\uD800-\uDBFF][\uDC00-\uDFFF]|\S)\s*$' -and
                $Matches[0] -cne $s.PromptText) {
              Set-PSReadLineOption -PromptText $Matches[0]
              $s.PromptText = $Matches[0]
            }
          }
        }
        # Vi mode sets its own cursor.
        $s.CursorSet = $false
        if ($s.Cursor -and "$($opt.EditMode)" -ne 'Vi') {
          $end += "$e[$($s.Cursor) q"
          $s.CursorSet = $true
        }
      }
    } catch {}

    # Where the next command starts from: read again, as the user's prompt
    # can run a program itself (a git prompt). With PSReadLine the wrapper
    # reads them once more when it accepts a line.
    $s.ExitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ValueOnly -ErrorAction Ignore
    $s.Error = if ($global:Error.Count) { $global:Error[0] } else { $null }
    $text + $end
  }

  if ($s.ReadLine) {
    function global:PSConsoleHostReadLine {
      [System.Diagnostics.DebuggerHidden()]
      param()
      # PSReadLine's function reads $? first, for its own use; calling it
      # first keeps that.
      $line = & $global:__GhosttyState.ReadLine
      $s = $global:__GhosttyState
      # An empty line runs nothing, and the next prompt follows.
      if (-not [string]::IsNullOrWhiteSpace($line)) {
        $e = [char]27
        $bel = [char]7
        $c = "$e]133;C$bel"
        if ($s.Title) {
          $c += "$e]2;$($line.Trim() -replace '[\x00-\x1f\x7f]+', ' ')$bel"
        }
        if ($s.CursorSet) { $c += "$e[0 q" }
        $s.Running = $true
        $s.ExitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ValueOnly -ErrorAction Ignore
        $s.Error = if ($global:Error.Count) { $global:Error[0] } else { $null }
        try { $Host.UI.Write($c) } catch {}
      }
      $line
    }
  }
}
