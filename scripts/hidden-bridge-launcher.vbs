Option Explicit

' Runs a program with its arguments, without a window, and passes on its exit code.
If WScript.Arguments.Count < 1 Then
    WScript.Quit 64
End If

Function QuoteArgument(value)
    QuoteArgument = """" & Replace(value, """", """""") & """"
End Function

Dim shell, command, index
command = QuoteArgument(WScript.Arguments(0))
For index = 1 To WScript.Arguments.Count - 1
    command = command & " " & QuoteArgument(WScript.Arguments(index))
Next
Set shell = CreateObject("WScript.Shell")
WScript.Quit shell.Run(command, 0, True)
