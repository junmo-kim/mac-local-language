import Foundation
import LangCore

func printUsage() {
    let usage = """
    maclang \(Version.current) — on-device translation and language detection for macOS

    USAGE:
      maclang <command> [options]

    COMMANDS:
      translate [TEXT] --to LANG [--from LANG|auto] [--strategy high-fidelity|low-latency] [--format text|json|yaml] [--timeout SEC] [--route auto|local|server]
      detect [TEXT] [--format text|json|yaml]
      languages [--from LANG] [--strategy S] [--format yaml|json] [--timeout SEC] [--route auto|local|server]
      speak [TEXT] --out FILE|- [--voice V] [--language L] [--speed X] [--format wav|pcm] [--timeout SEC] [--route auto|local|server]
      voices [--language L] [--format yaml|json]
      transcribe FILE|- [--language L] [--format text|json|verbose_json|srt|vtt] [--timeout SEC] [--route auto|local|server]
      transcribe --list-languages [--format yaml|json]
      generate [PROMPT] [--instructions TEXT] [--temperature T] [--max-tokens N] [--schema FILE] [--stream] [--format text|json] [--timeout SEC] [--route auto|local|server]
      doctor [--format yaml|json]
      service install [--host H] [--port N] | uninstall | start | stop | status [--format yaml|json]
      serve [--host H] [--port N] [--max-body-kib K] [--max-audio-mib M] [--engine-timeout SEC] [--generate-timeout SEC]
      --version | --help

    TEXT is read from stdin when omitted. Data goes to stdout, errors to stderr as
    `error: <message> (<code>)`. Run `maclang <command> --help` for details.
    """
    IO.emitText(usage + "\n")
}

let arguments = Array(CommandLine.arguments.dropFirst())

func dispatch(_ args: [String]) async -> Int32 {
    guard let sub = args.first else {
        printUsage()
        return ExitCode.usage.rawValue
    }
    let rest = Array(args.dropFirst())
    do {
        switch sub {
        case "translate": return try await TranslateCommand.run(rest)
        case "detect":    return try await DetectCommand.run(rest)
        case "languages": return try await LanguagesCommand.run(rest)
        case "speak":     return try await SpeakCommand.run(rest)
        case "voices":    return try await VoicesCommand.run(rest)
        case "transcribe": return try await TranscribeCommand.run(rest)
        case "generate":  return try await GenerateCommand.run(rest)
        case "doctor":    return try await DoctorCommand.run(rest)
        case "serve":     return try await ServeCommand.run(rest)
        case "service":   return try await ServiceCommand.run(rest)
        case "help", "-h", "--help": printUsage(); return ExitCode.success.rawValue
        case "version", "--version": IO.emitText("maclang \(Version.current)\n"); return ExitCode.success.rawValue
        default:
            IO.warn(CLIError("unknown command '\(sub)'", fix: "run `maclang --help`; commands: translate, detect, languages, speak, voices, transcribe, generate, doctor, serve, service",
                             field: "command", received: sub).report)
            return ExitCode.usage.rawValue
        }
    } catch let error as CLIError {
        IO.warn(error.report)
        return error.exitCode
    } catch {
        IO.warn(CLIError("unexpected failure", code: .internalError).report)
        return ExitCode.runtimeError.rawValue
    }
}

guard let code = await IO.withProcessDataOutputBoundary({
    AppMode.shouldEnter() ? await AppMode.run() : await dispatch(arguments)
}) else {
    IO.warn("error: could not reserve stdout for structured output")
    exit(ExitCode.runtimeError.rawValue)
}
exit(code)
