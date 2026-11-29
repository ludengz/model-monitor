Option Explicit

If WScript.Arguments.Count <> 2 Then
    WScript.Quit 64
End If

Function QuoteArgument(value)
    QuoteArgument = """" & Replace(value, """", """""") & """"
End Function

Dim shell, command
command = QuoteArgument(WScript.Arguments(0)) & " " & QuoteArgument(WScript.Arguments(1))
Set shell = CreateObject("WScript.Shell")
WScript.Quit shell.Run(command, 0, True)
