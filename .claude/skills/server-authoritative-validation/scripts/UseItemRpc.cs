// NGO server Rpc: sender from RpcParams, rate limit first, owner check, Core decides, rejection to the sender only.
// Adapt into: the NetworkBehaviour that owns the Rpc (method only)
// Unverified: not compiled or run (no Unity project in this repo).
[Rpc(SendTo.Server)]
public void UseItemRpc(int slot, RpcParams rpcParams = default)
{
    ulong sender = rpcParams.Receive.SenderClientId;
    if (!_limiter.TryConsume(sender, _clock.Tick))
        return;

    if (OwnerClientId != sender)
    {
        RejectToSender(sender, UseItemRejection.NotAllowed);
        return;
    }

    // Core decides; the handler only applies an accepted result.
    UseItemResult result = _inventoryRules.TryUse(_inventory, slot, _clock.Tick);
    if (!result.IsAccepted)
    {
        RejectToSender(sender, result.Rejection);
        return;
    }

    _inventory = result.Inventory;
}
