# Offline SAF tests. Run from the repository root with the cached Android SDK and Robolectric jars.
New-Item -ItemType Directory -Path _work/ultra-imports -Force | Out-Null
$ErrorActionPreference='Stop'
$javaWork = (Resolve-Path '_work/ultra-imports').Path
$androidJar=(Resolve-Path '.tools/next-android/sdk/platforms/android-35/android.jar').Path
$flutterJar=(Resolve-Path '.tools/flutter/bin/cache/artifacts/engine/android-arm64-release/flutter.jar').Path
$jars = Get-ChildItem -Path .tools/android-framework/jars/ -Filter '*.jar' | Select-Object -ExpandProperty FullName
$sdk=(Resolve-Path .tools/android-framework/sdk).Path
$cp=(@($javaWork,$androidJar,$flutterJar)+$jars) -join ';'
javac -encoding UTF-8 -proc:none -cp $cp -d $javaWork android/src/main/java/app/togata/next/ImportedMedia.java android/src/main/java/app/togata/next/MobileImports.java test/ultra_imports_android/MobileImportsChecks.java
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
java "-Djava.io.tmpdir=$javaWork" "-Dfile.encoding=UTF-8" "-Drobolectric.offline=true" "-Drobolectric.dependency.dir=$sdk" "-Djava.awt.headless=true" -cp $cp org.junit.runner.JUnitCore app.togata.next.MobileImportsChecks
exit $LASTEXITCODE
