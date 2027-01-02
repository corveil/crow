import CrowEngine
import CrowIPC

/// `machine-doctor` (`crow machine doctor`): a read, and local-only
/// (`RPCWebSocketHandler.localOnlyDenial`). It reads the gateway keys, which
/// can run `op read` here, and names folders on this machine. Not exported
/// over MCP.
func makeMachineDoctorHandlers(doctor: MachineDoctor) -> [String: CommandRouter.Handler] {
    [
        "machine-doctor": { params in
            try await mapRPCError {
                let workspace: String?
                switch params["workspace"] {
                case nil, .null?: workspace = nil
                case .string(let s)?: workspace = s
                default: throw RPCError.invalidParams("workspace must be a string")
                }
                let checks: [MachineDoctorCheck]
                do {
                    checks = try await doctor.run(workspace: workspace)
                } catch let unknown as MachineDoctor.UnknownWorkspace {
                    throw RPCError.invalidParams(
                        "no workspace named \(unknown.name) on this machine (crow workspace list shows them)")
                }
                let failures = checks.filter { $0.status == .fail }.count
                return [
                    "ok": .bool(failures == 0), "failures": .int(failures),
                    "warnings": .int(checks.filter { $0.status == .warn }.count),
                    "checks": .array(checks.map(\.json)),
                ]
            }
        },
    ]
}
