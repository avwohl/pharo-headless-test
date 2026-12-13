"Setup Fake GUI Environment for Headless Pharo.

 Creates a virtual display with a running Morphic world loop so that
 GUI-dependent code (Spec presenters, menus, morphs) works without a
 real display driver. After loading, you can:

   FakeGUI clickMenuItemNamed: 'Save'.
   FakeGUI clickButtonNamed: 'OK' in: aPresenter.
   FakeGUI screenshotToFile: '/tmp/screenshot.png'.
   FakeGUI screenshot. ""returns the Display Form""

 Usage:
   pharo --headless Pharo.image eval --save \
     '''setup_fake_gui.st'' asFileReference fileIn'

 Works on: Pharo 13, Pharo 14, Pharo 15, any Spur VM (Cog JIT, interpreter, Mac Catalyst)
 Dependencies: none (pure Smalltalk)"!

"=== Step 1: Ensure Display and World exist ==="

"Create Display Form if missing"
(Smalltalk globals at: #Display ifAbsent: [nil]) ifNil: [
  | form |
  form := Form extent: 1024@768 depth: 32.
  Smalltalk globals at: #Display put: form].

"Pharo 15 installs a DesktopWorldMorph. WorldMorph allInstances misses
 subclasses, so that check replaced the desktop and lost its hand and
 event handlers. Keep the installed world."
World ifNil: [
  | world |
  world := WorldMorph new.
  world addHand: HandMorph new.
  world extent: 1024@768.
  world color: Color white.
  ActiveWorld := world.
  World := world].

"=== Step 2: Install MorphicUIManager and start UI process ==="

"Switch from NonInteractiveUIManager to MorphicUIManager so that
 the UI process runs and deferred blocks execute."
(UIManager default class == MorphicUIManager) ifFalse: [
  MorphicUIManager new beDefault].

"Ensure the UI process is running (MorphicRenderLoop doOneCycleWhile:)"
(UIManager default respondsTo: #uiProcess) ifTrue: [
  | proc |
  proc := UIManager default uiProcess.
  (proc isNil or: [proc isTerminated]) ifTrue: [
    MorphicUIManager new spawnNewProcess]].

"=== Step 3: Patch Morph>>activate/passivate to handle nil submorphs ==="

"In headless mode, submorphs can contain nil entries when layout hasn't
 fully initialized. This causes 'receiver of activate is nil' errors."
"Compile each patch into the protocol the method already has.  Pharo 13
 keeps #passivate in the extension protocol *Polymorph-Widgets; Pharo 14 moved
 it into Morphic-Core, so compiling into *Polymorph-Widgets there made a new,
 baseline-less package and ReleaseTest>>testNoOrphanPackage failed.  The
 literal names are the fallback for an image that lacks the method."
Morph compile: 'activate
  "Make receiver and submorphs able to respond to events."
  self submorphsDo: [:m | m ifNotNil: [m activate]]'
  classified: ((Morph includesSelector: #activate)
    ifTrue: [(Morph >> #activate) protocolName]
    ifFalse: ['*Morphic-Widgets-Windows']).

Morph compile: 'passivate
  "Make receiver and submorphs unable to respond to events."
  self submorphsDo: [:m | m ifNotNil: [m passivate]]'
  classified: ((Morph includesSelector: #passivate)
    ifTrue: [(Morph >> #passivate) protocolName]
    ifFalse: ['*Polymorph-Widgets'])!

"=== Step 3b: one Morphic actor at a time ==="

"Morphic is not safe for two processes.  In an interactive session the tests
 run in the UI process, and in a headless session of the stock tools no UI
 process runs.  This harness runs the tests in the runner process while the
 Morphic UI process and the cycle loop of FakeGUI run World cycles, so that a
 test that waits for a deferred action gets it.

 The run queue rule does not keep the two apart: the image runs with
 preemptionYields, so each time a process of a higher priority (a timer) runs,
 the test process goes behind the other processes of its priority, and a
 World cycle can start in the middle of the work of the test.  Measured
 2026-11-17 on stock Cog: StMethodBrowserTest failed in 3 of 30 class runs
 with ''index out of range'' in Morph>>privateAddAllMorphs:atIndex:.  The UI
 process ran TabSelectorMorph>>updateTabs (layout of the window, from
 doOneCycle) between removeAllMorphs and addAllMorphs: of the same method in
 the test process.

 The gate: a World cycle of a process that is not the test process starts only
 when the test process does not want the processor (it waits on a semaphore:
 a Delay, a deferred action, a lock), or when no test process is set.  A test
 process that was preempted is in a run queue (Process>>isReady).  The runner
 sets the global FakeGUITestProcess (FakeGUI class>>testProcess:).  The method
 has no reference to a class of the harness, so the package of
 MorphicRenderLoop gets no new dependency.

 Known limit: the gate acts when a cycle starts.  A test process that wakes
 while a cycle of another process is in work can still run in the middle of
 that cycle, and the UI process and the cycle loop of FakeGUI are two actors
 for each other.  Measured 2026-11-17: StMethodBrowserTest had 7 bad class
 runs of 80 on stock Cog before the gate.  With the gate, 30 of 30 class runs
 on stock Cog and 10 of 10 on our VM are clean.  With the first form of the
 gate (a test of suspendingList and no wait), 90 of 90 class runs on stock Cog
 were clean and a full sweep had no batch that stopped."
"Keep the image's cycle implementation. Pharo 15 cycles the render loop's
 own world and the extra worlds and no longer has WorldMorph class>>doOneCycle."
| cycle body |
cycle := MorphicRenderLoop >> #doOneCycle.
body := cycle sourceCode allButFirst: cycle selector size.
(body includesSubstring: '#FakeGUITestProcess') ifFalse: [
MorphicRenderLoop compile: ('doOneCycle
  "Harness (setup_fake_gui.st, Step 3b): no World cycle of another process in the middle of the work of the test process."
  | testProcess |
  testProcess := Smalltalk globals at: #FakeGUITestProcess ifAbsent: [ nil ].
  (testProcess notNil
    and: [ testProcess ~~ Processor activeProcess
    and: [ testProcess isReady ] ]) ifTrue: [
      "The test process can run: no cycle now.  The short wait gives the processor to a test process of a lower priority too (doOneCycleWhile: has only a yield, and the pause between cycles is inside the cycle)."
      ^ (Delay forMilliseconds: 1) wait ].
  ', body)
  classified: cycle protocolName ]!

"=== Step 4: FakeGUI helper class ==="

ShiftClassInstaller make: [:builder |
  builder
    name: #FakeGUI;
    superclass: Object;
    package: 'Tests-FakeGUI']!

"--- The test process (see Step 3b) ---"

FakeGUI class compile: 'testProcess: aProcessOrNil
  "The process that runs the tests.  World cycles of other processes wait while this process can run.  nil ends the rule."
  aProcessOrNil
    ifNil: [ Smalltalk globals removeKey: #FakeGUITestProcess ifAbsent: [ ] ]
    ifNotNil: [ Smalltalk globals at: #FakeGUITestProcess put: aProcessOrNil ]' classified: 'running'!

"--- World stepping ---"

FakeGUI class compile: 'ensureWorldStepping
  "Force world cycles to process pending deferred blocks."
  | world |
  world := World.
  world ifNotNil: [
    3 timesRepeat: [
      [world doOneCycleNow] on: Error do: [:e |]]]' classified: 'world'!

"--- Opening presenters ---"

FakeGUI class compile: 'openPresenter: aPresenter
  "Open a presenter and wait for it to be built."
  | window |
  window := aPresenter open.
  self ensureWorldStepping.
  ^ window' classified: 'opening'!

"--- Menu and button interaction ---"

FakeGUI class compile: 'findMenuItemNamed: aString in: aMorph
  "Recursively find a menu item morph by label text."
  | result |
  result := nil.
  aMorph submorphsDo: [:m |
    result ifNil: [
      ((m respondsTo: #contents) and: [
        [m contents asString = aString] on: Error do: [:e | false]])
          ifTrue: [result := m].
      result ifNil: [
        ((m respondsTo: #label) and: [
          [m label asString = aString] on: Error do: [:e | false]])
            ifTrue: [result := m]].
      result ifNil: [
        ((m respondsTo: #labelString) and: [
          m labelString notNil and: [
            [m labelString asString = aString] on: Error do: [:e | false]]])
              ifTrue: [result := m]].
      result ifNil: [
        result := self findMenuItemNamed: aString in: m]]].
  ^ result' classified: 'menus'!

FakeGUI class compile: 'clickMenuItemNamed: aString
  "Find and click a menu item by name in the world."
  | world item |
  world := World ifNil: [WorldMorph allInstances first].
  item := self findMenuItemNamed: aString in: world.
  item ifNil: [^ self error: ''Menu item not found: '', aString].
  item mouseDown: (MouseButtonEvent new
    setPosition: item bounds center;
    yourself).
  item mouseUp: (MouseButtonEvent new
    setPosition: item bounds center;
    yourself).
  self ensureWorldStepping.
  ^ item' classified: 'menus'!

FakeGUI class compile: 'clickButtonNamed: aString in: aPresenterOrMorph
  "Find and click a button by label in a presenter window or morph."
  | morph target |
  morph := (aPresenterOrMorph respondsTo: #window)
    ifTrue: [aPresenterOrMorph window ifNotNil: [:w | w morph]]
    ifFalse: [aPresenterOrMorph].
  morph ifNil: [^ self error: ''No morph to search in''].
  target := self findMenuItemNamed: aString in: morph.
  target ifNil: [^ self error: ''Button not found: '', aString].
  target mouseDown: (MouseButtonEvent new
    setPosition: target bounds center;
    yourself).
  target mouseUp: (MouseButtonEvent new
    setPosition: target bounds center;
    yourself).
  self ensureWorldStepping.
  ^ target' classified: 'menus'!

"--- Querying morphs ---"

FakeGUI class compile: 'allMorphsNamed: aString
  "Find all morphs in the world that display the given text."
  | results world |
  results := OrderedCollection new.
  world := World ifNil: [WorldMorph allInstances first].
  self collectMorphsNamed: aString in: world into: results.
  ^ results' classified: 'querying'!

FakeGUI class compile: 'collectMorphsNamed: aString in: aMorph into: results
  "Recursively collect morphs matching a name."
  aMorph submorphsDo: [:m |
    (m respondsTo: #contents) ifTrue: [
      ([m contents asString = aString] on: Error do: [:e | false])
        ifTrue: [results add: m]].
    (m respondsTo: #label) ifTrue: [
      ([m label asString = aString] on: Error do: [:e | false])
        ifTrue: [results add: m]].
    self collectMorphsNamed: aString in: m into: results]' classified: 'querying'!

FakeGUI class compile: 'findWidgetOfType: aClass in: aPresenterOrMorph
  "Find first widget of given class in a presenter or morph tree."
  | morph |
  morph := (aPresenterOrMorph respondsTo: #window)
    ifTrue: [aPresenterOrMorph window ifNotNil: [:w | w morph]]
    ifFalse: [aPresenterOrMorph].
  morph ifNil: [^ nil].
  ^ self findMorphOfType: aClass in: morph' classified: 'querying'!

FakeGUI class compile: 'findMorphOfType: aClass in: aMorph
  "Recursively find first morph of given class."
  | result |
  (aMorph isKindOf: aClass) ifTrue: [^ aMorph].
  result := nil.
  aMorph submorphsDo: [:m |
    result ifNil: [
      result := self findMorphOfType: aClass in: m]].
  ^ result' classified: 'querying'!

"--- Screenshots ---"

FakeGUI class compile: 'screenshot
  "Return the current Display Form after stepping the world.
   The form contains whatever the Morphic world has rendered."
  self ensureWorldStepping.
  ^ Display' classified: 'screenshots'!

FakeGUI class compile: 'screenshotToFile: aFilePath
  "Render the world and save the Display as a PNG file.
   Returns the file path.

   Example:
     FakeGUI screenshotToFile: ''/tmp/screenshot.png''"
  | form |
  self ensureWorldStepping.
  form := Display.
  form writePNGFileNamed: aFilePath.
  ^ aFilePath' classified: 'screenshots'!

FakeGUI class compile: 'screenshotOf: aMorph
  "Render a specific morph to a Form and return it."
  | form |
  form := aMorph imageForm.
  ^ form' classified: 'screenshots'!

FakeGUI class compile: 'screenshotOf: aMorph toFile: aFilePath
  "Render a specific morph and save as PNG.

   Example:
     FakeGUI screenshotOf: World toFile: ''/tmp/world.png''.
     FakeGUI screenshotOf: somePresenter window morph toFile: ''/tmp/dialog.png''"
  | form |
  form := aMorph imageForm.
  form writePNGFileNamed: aFilePath.
  ^ aFilePath' classified: 'screenshots'!

FakeGUI class compile: 'startCycleLoop
  "Fork a Delay-paced World-cycle loop so deferred UI work actually runs.

   Stock CI runs tests IN the UI process, so Morph tests that call
   waitUntilUIRedrawed hit the direct doOneCycle branch.  Our runner forks
   tests as plain processes; the tests then DEFER a semaphore signal to the
   World and wait for a UI cycle that otherwise never comes — FTTableMorph /
   Sp* tree+table adapter tests read back empty submorphs (2026-07-06).

   Priority 40 + a 25ms Delay pace keeps it cooperative: while a test
   computes, the loop stays parked behind it (Cog same-priority rule);
   the moment the test blocks in a UI wait, the loop is the only ready
   P40 process, cycles, and delivers the deferred signal.  Each cycle is
   error-guarded — a failed draw must not kill the loop.  The runner
   startUp: calls this AFTER its Morphic-process suspension sweep, so the
   loop is never swept."
  | p |
  "Always replace: a loop revived from a snapshot arrives suspended (the
   startup sweep sees its Morphic frames) — terminate it and fork fresh."
  (Smalltalk globals at: #FakeGUICycleLoop ifAbsent: [nil]) ifNotNil: [:old |
    [old terminate] on: Error do: [:e | ]].
  Smalltalk at: #FakeGUICycleCount put: 0.
  "PHASE MARKER, diagnostic only — no behaviour change.
   Five hypotheses for the one surviving death have now been tested and
   refuted at ~55 min a run (suspend, Process>>terminate, escaping exception,
   fork-outside, widened guard).  Stop guessing mechanisms: record which
   STATEMENT the loop last entered, so the phase left behind at the death names
   the thing it never returned from.  FakeGUICyclePhase is read by the runner''s
   restart line alongside term/susp/ctxNil."
  p := [[ Smalltalk at: #FakeGUICyclePhase put: #cycle.
          [ MorphicRenderLoop new doOneCycle.
            Smalltalk at: #FakeGUICycleCount put:
              (Smalltalk at: #FakeGUICycleCount ifAbsent: [0]) + 1 ] on: Error do: [:e | ].
          Smalltalk at: #FakeGUICyclePhase put: #delay.
          (Delay forMilliseconds: 25) wait.
          Smalltalk at: #FakeGUICyclePhase put: #looped ] repeat] forkAt: 40.
  "Un-adopt the loop from SUnit''s process monitor.  Root cause of the loop
   deaths, measured 2026-08-15 by hooking Process>>terminate and catching the
   caller: ProcessMonitorTestService>>handleNewProcess: adds EVERY process
   forked while a TestExecutionEnvironment is active to its forkedProcesses
   WeakSet, and cleanUpAfterTest sends #terminate to all of them.  This loop is
   forked from SUnitRunner (and re-forked by the revival between classes), i.e.
   inside that scope, so the monitor cannot tell it from a process a test
   leaked, and the next test case that ends kills it.
   Removing just this one process from the set is deliberate: disabling the
   sweep (shouldTerminateProcesses: false) would also stop genuinely leaked test
   processes being reaped, which is isolation we want to keep."
  [ | env |
    env := CurrentExecutionEnvironment value.
    (env respondsTo: #services) ifTrue: [
      env services do: [:svc |
        (svc respondsTo: #forkedProcesses) ifTrue: [
          svc forkedProcesses remove: p ifAbsent: [ ]]]]
  ] on: Error do: [:e | ].
  Smalltalk at: #FakeGUICycleLoop put: p.
  ^ p' classified: 'running'!

"=== Image compatibility patches ==="

"OCCalledMethodProxy (used by OCSpecialSelectorTest) is installed in a class's
 method dictionary via addSelectorSilently:withMethod:.  That path ends up at
 Symbol class>>recordSelector:, which lazily calls rebuildSelectorTable the
 first time.  rebuildSelectorTable iterates allMethods and sends #selector to
 each — if a proxy is installed before the table is built, the iteration
 fails because OCCalledMethodProxy doesn't respond to #selector.  Patch the
 proxy to delegate #selector (and #methodClass) to its originalMethod."
(Smalltalk globals at: #OCCalledMethodProxy ifAbsent: [nil]) ifNotNil: [:cls |
  cls compile: 'selector
  ^ originalMethod selector' classified: 'accessing'.
  cls compile: 'methodClass
  ^ originalMethod methodClass' classified: 'accessing'.
].

"Force SelectorTable to build now (before any test-installed proxies), so any
 later addSelectorSilently:withMethod: just appends to the existing table."
Symbol selectorTable!

"=== Declare the harness packages in a baseline ===
 ReleaseTest>>testNoOrphanPackage rejects every package not declared by
 some BaselineOf subclass.  Declaring Tests-Runner/Tests-FakeGUI in a
 tiny baseline keeps the harness honest without hiding its classes in an
 upstream package (which would trip SystemDependenciesTest fences)."
ShiftClassInstaller make: [:builder |
  builder
    name: #BaselineOfSUnitHarness;
    superclass: (Smalltalk globals at: #BaselineOf);
    package: 'BaselineOfSUnitHarness']!

BaselineOfSUnitHarness compile: 'baseline: spec
  <baseline>
  spec for: #common do: [
    spec
      package: ''Tests-Runner'';
      package: ''Tests-FakeGUI'';
      package: ''BaselineOfSUnitHarness'' ]' classified: 'baselines'!

"=== Done ==="
Transcript show: 'FakeGUI environment installed'; cr!
