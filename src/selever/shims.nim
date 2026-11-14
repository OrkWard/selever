import std/[algorithm, json, os, sets, strutils, times]

import ./[catalog, installer, layout, lockfile, namemap]

proc runtimeCommands(installed: InstalledSelection): seq[string] =
  let root = runtimeInstallDir(installed.tool, installed.version)
  case installed.tool.kind
  of tkNodejs:
    result.add "node"
    if installed.version == "system" or installed.version.startsWith("path:"):
      result.add ["npm", "npx", "corepack"]
      return
    let moduleRoot =
      when defined(windows): root / "node_modules"
      else: root / "lib" / "node_modules"
    if fileExists(moduleRoot / "npm" / "bin" / "npm-cli.js"):
      result.add ["npm", "npx"]
    if fileExists(moduleRoot / "corepack" / "dist" / "corepack.js"):
      result.add "corepack"
  of tkGolang:
    result.add ["go", "gofmt"]
  of tkZig:
    result.add "zig"
  of tkZls:
    result.add "zls"
  else:
    discard

proc managedShimsPath(): string =
  configRoot() / "managed-shims.json"

proc loadManagedShims(): HashSet[string] =
  let path = managedShimsPath()
  if not fileExists(path):
    return
  let document = parseJson(readFile(path))
  if document.kind != JArray:
    raise newException(ValueError, "invalid managed shim registry: " & path)
  for item in document.items:
    if item.kind != JString:
      raise newException(ValueError, "invalid managed shim registry: " & path)
    result.incl item.getStr()

proc saveManagedShims(managed: HashSet[string]) =
  createDir(configRoot())
  var names: seq[string]
  for name in managed.items:
    names.add name
  names.sort()
  var document = newJArray()
  for name in names:
    document.add %name
  let path = managedShimsPath()
  let temporary = path & ".tmp"
  writeFile(temporary, $document & "\n")
  moveFile(temporary, path)

proc isLegacyManaged(command: string): bool =
  let marker = shimDir() / (command & ".shim")
  fileExists(marker) and readFile(marker).contains("# globver-managed")

proc sameBuild(a, b: string): bool =
  getFileSize(a) == getFileSize(b) and
    getLastModificationTime(a) == getLastModificationTime(b)

proc stageDispatcher*(dispatcher = getAppFilename()): string =
  ## Windows has no exec, so every running shim keeps its dispatcher image
  ## locked. Shims link to a copy owned by selever; an upgrade renames the
  ## busy copy aside and moves the new one in, which Windows allows.
  result = dispatcherPath()
  try:
    if fileExists(result) and (sameFile(dispatcher, result) or
        sameBuild(dispatcher, result)):
      return
  except OSError:
    discard
  let directory = parentDir(result)
  var lock = acquireInstallLock(directory / "selever.lock")
  defer: lock.release()
  let name = extractFilename(result)
  for kind, path in walkDir(directory):
    let entry = extractFilename(path)
    if kind == pcFile and (entry.startsWith(name & ".old-") or
        entry.startsWith(name & ".new-")):
      discard tryRemoveFile(path)
  if fileExists(result) and sameBuild(dispatcher, result):
    return
  let suffix = $getTime().toUnix & "-" & $getCurrentProcessId()
  let staged = result & ".new-" & suffix
  copyFile(dispatcher, staged)
  if fileExists(result):
    moveFile(result, result & ".old-" & suffix)
  moveFile(staged, result)

proc dispatcherTarget(dispatcher: string): string =
  when defined(windows):
    stageDispatcher(dispatcher)
  else:
    # getAppFilename resolves symlinks, so a Homebrew install yields a
    # versioned Cellar path that vanishes on upgrade. Prefer the stable PATH
    # entry that reaches the same binary, e.g. /opt/homebrew/bin/selever.
    let ownShims = normalizedPath(shimDir())
    for directory in getEnv("PATH").split(PathSep):
      if directory.len == 0 or
          cmpPaths(normalizedPath(directory), ownShims) == 0:
        continue
      let candidate = directory / "selever"
      try:
        if fileExists(candidate) and sameFile(candidate, dispatcher):
          return candidate
      except OSError:
        discard
    dispatcher

proc ensureShim(command, source: string; alreadyManaged: bool) =
  if command.len == 0 or command.toLowerAscii() == "selever" or
      command.contains('/') or command.contains('\\'):
    raise newException(ValueError, "invalid shim command: " & command)

  createDir(shimDir())
  let destination =
    when defined(windows): shimDir() / (command & ".exe")
    else: shimDir() / command

  if fileExists(destination) or symlinkExists(destination):
    try:
      if sameFile(source, destination):
        return
    except OSError:
      discard
    if isLegacyManaged(command) or alreadyManaged:
      removeFile(destination)
      let marker = shimDir() / (command & ".shim")
      if fileExists(marker):
        removeFile(marker)
    else:
      raise newException(ValueError,
        "refusing to replace unmanaged shim: " & destination)

  createSymlink(source, destination)

proc syncShims*(installed: openArray[InstalledSelection];
                dispatcher = getAppFilename()) =
  var lock = acquireInstallLock(configRoot() / "managed-shims.lock")
  defer: lock.release()
  var managed = loadManagedShims()
  let source = dispatcherTarget(dispatcher)
  var commands = allMappedCommands()
  for selection in installed:
    if selection.tool.isRuntime:
      commands.add selection.runtimeCommands
  for command in commands:
    ensureShim(command, source, command in managed)
    managed.incl command
  saveManagedShims(managed)
