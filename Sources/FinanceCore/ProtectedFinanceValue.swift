#if FINANCE_ISOLATED_TESTS
// Keep default diagnostic output separate from explicitly rendered, protected views.
protocol ProtectedFinanceValue: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}
extension ProtectedFinanceValue {
    var description:String { "Protected finance value" }
    var debugDescription:String { description }
    var customMirror:Mirror { Mirror(self,children:EmptyCollection<(label:String?,value:Any)>()) }
}

extension EntityStream: ProtectedFinanceValue {}
extension EntityStream.Edit: ProtectedFinanceValue {}
extension EntityStream.Edit.Body: ProtectedFinanceValue {}
extension EntityStream.Cell: ProtectedFinanceValue {}
extension EntityStream.Month: ProtectedFinanceValue {}
extension EntityStream.Month.Contribution: ProtectedFinanceValue {}
extension EntityDue: ProtectedFinanceValue {}
extension EntitySaving: ProtectedFinanceValue {}
extension EntityPosition: ProtectedFinanceValue {}
extension EntityLedger: ProtectedFinanceValue {}
extension EntityProof: ProtectedFinanceValue {}
extension FinanceRecord: ProtectedFinanceValue {}
extension FinanceRecord.Envelope: ProtectedFinanceValue {}
extension Ledger: ProtectedFinanceValue {}
extension Entry: ProtectedFinanceValue {}
extension Posting: ProtectedFinanceValue {}
extension Statement: ProtectedFinanceValue {}
extension ExpenseClaim: ProtectedFinanceValue {}
extension Trade: ProtectedFinanceValue {}
extension Position: ProtectedFinanceValue {}
#endif
