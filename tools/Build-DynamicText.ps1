#Requires -Version 7.3
param([string]$SourceDll, [string]$CecilDll, [string]$OutputDll)

$ErrorActionPreference = 'Stop'
$tables = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $PSScriptRoot '..\translation\dynamic.json') | ConvertFrom-Json -AsHashtable
$source = (Get-Item -LiteralPath $SourceDll).FullName
$destination = [IO.Path]::GetFullPath($OutputDll)
if ($source -eq $destination) {
    throw '원본과 출력 파일의 경로가 같습니다.'
}
if ((Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $tables.sourceSha256) {
    throw '지원하는 Rogue Tower 원본 DLL의 해시와 다릅니다.'
}

Add-Type -Path (Get-Item -LiteralPath $CecilDll).FullName
$resolver = [Mono.Cecil.DefaultAssemblyResolver]::new()
$resolver.AddSearchDirectory([IO.Path]::GetDirectoryName($source))
$reader = [Mono.Cecil.ReaderParameters]::new()
$reader.AssemblyResolver = $resolver
$module = [Mono.Cecil.ModuleDefinition]::ReadModule($source, $reader)
try {
    $changed = 0
    foreach ($entry in $tables.literals.GetEnumerator()) {
        $typeName, $methodName = $entry.Key.Split('.', 2)
        $methods = @($module.GetType($typeName).Methods | Where-Object Name -CEQ $methodName)
        if ($methods.Count -ne 1) {
            throw "메서드 식별 실패: $($entry.Key)"
        }
        $found = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($instruction in $methods[0].Body.Instructions) {
            if ($instruction.OpCode.Code -eq [Mono.Cecil.Cil.Code]::Ldstr -and $entry.Value.ContainsKey($instruction.Operand)) {
                $sourceText = $instruction.Operand
                $null = $found.Add($sourceText)
                $translatedText = [string]$entry.Value[$sourceText]
                if ($entry.Key -ceq 'LevelLoader.GetLoadingText' -and $translatedText.Length -ne $sourceText.Length) {
                    throw '로딩 애니메이션 문구는 원본과 같은 10글자여야 합니다.'
                }
                $instruction.Operand = $translatedText
                $changed++
            }
        }
        if ($found.Count -ne $entry.Value.Count) {
            $missing = $entry.Value.Keys | Where-Object { !$found.Contains($_) }
            throw "원문 누락: $($entry.Key) $missing"
        }
    }

    $towerUI = $module.GetType('TowerUI')
    $priorityType = $module.GetType('Tower/Priority')
    $fields = @($priorityType.Fields | Where-Object HasConstant | Sort-Object Constant)
    if ($fields.Count -ne $tables.priority.Count) {
        throw '타워 우선순위 항목 수가 다릅니다.'
    }
    $label = [Mono.Cecil.MethodDefinition]::new('GetKoreanPriorityLabel', [Mono.Cecil.MethodAttributes]'Private, Static, HideBySig', $module.TypeSystem.String)
    $label.Parameters.Add([Mono.Cecil.ParameterDefinition]::new([Mono.Cecil.ByReferenceType]::new($priorityType)))
    $towerUI.Methods.Add($label)
    $il = $label.Body.GetILProcessor()
    $targets = [Mono.Cecil.Cil.Instruction[]]::new($fields.Count)
    for ($index = 0; $index -lt $fields.Count; $index++) {
        $field = $fields[$index]
        if ($field.Constant -ne $index -or !$tables.priority.ContainsKey($field.Name)) {
            throw "알 수 없는 우선순위: $($field.Name)"
        }
        $targets[$index] = $il.Create([Mono.Cecil.Cil.OpCodes]::Ldstr, [string]$tables.priority[$field.Name])
    }
    $il.Emit([Mono.Cecil.Cil.OpCodes]::Ldarg_0)
    $il.Emit([Mono.Cecil.Cil.OpCodes]::Ldind_I4)
    $il.Emit([Mono.Cecil.Cil.OpCodes]::Switch, $targets)

    $views = 'SetStats', 'TogglePriorityUp', 'TogglePriorityDown', 'PastePriorities'
    $mapped = 0
    foreach ($method in $towerUI.Methods | Where-Object { $_.Name -in $views }) {
        foreach ($instruction in $method.Body.Instructions) {
            if ($instruction.OpCode.Code -ne [Mono.Cecil.Cil.Code]::Constrained -or $instruction.Operand.FullName -cne $priorityType.FullName) {
                continue
            }
            $call = $instruction.Next
            if ($call.OpCode.Code -ne [Mono.Cecil.Cil.Code]::Callvirt -or $call.Operand.FullName -cne 'System.String System.Object::ToString()' -or $call.Next.Operand.FullName -cne 'System.Void UnityEngine.UI.Text::set_text(System.String)') {
                throw "타워 우선순위 표시 코드가 다릅니다: $($method.Name)"
            }
            if ($mapped -eq 0) {
                $il.Emit([Mono.Cecil.Cil.OpCodes]::Ldarg_0)
                $il.Emit([Mono.Cecil.Cil.OpCodes]::Constrained, $priorityType)
                $il.Emit([Mono.Cecil.Cil.OpCodes]::Callvirt, $call.Operand)
                $il.Emit([Mono.Cecil.Cil.OpCodes]::Ret)
            }
            $instruction.OpCode = [Mono.Cecil.Cil.OpCodes]::Nop
            $instruction.Operand = $null
            $call.OpCode = [Mono.Cecil.Cil.OpCodes]::Call
            $call.Operand = $label
            $mapped++
        }
    }
    if ($mapped -ne 6) {
        throw "우선순위 표시 위치 수가 다릅니다: $mapped"
    }
    foreach ($target in $targets) {
        $il.Append($target)
        $il.Emit([Mono.Cecil.Cil.OpCodes]::Ret)
    }
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
    $module.Write($destination)
    Write-Output ("표시 문자열 {0}곳, 우선순위 표시 {1}곳, 우선순위 {2}종" -f $changed, $mapped, $fields.Count)
}
finally {
    $module.Dispose()
    $resolver.Dispose()
}
