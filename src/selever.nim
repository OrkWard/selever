import std/os

import selever/[cli, dispatch, layout, shims]

proc refreshDispatcher() =
  ## Running selever directly picks up upgrades without a reinstall.
  when defined(windows):
    if not fileExists(dispatcherPath()):
      return
    try:
      discard stageDispatcher()
    except CatchableError as error:
      stderr.writeLine("selever: could not refresh dispatcher: " & error.msg)

proc main(): int =
  let arguments = commandLineParams()
  try:
    if invocationName(paramStr(0)) == "selever":
      refreshDispatcher()
      return runCli(arguments)

    let resolved = resolveCommand(invocationName(paramStr(0)), getCurrentDir())
    return runResolved(resolved, arguments)
  except CatchableError as error:
    stderr.writeLine("selever: " & error.msg)
    return QuitFailure

when isMainModule:
  quit(main())
