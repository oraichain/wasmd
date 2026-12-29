package types

import (
	errorsmod "cosmossdk.io/errors"

	sdk "github.com/cosmos/cosmos-sdk/types"
	sdkerrors "github.com/cosmos/cosmos-sdk/types/errors"
)

var _ sdk.Msg = &MsgDeployLiquidity{}

// ValidateBasic performs stateless checks. Coins.Validate accepts an empty set,
// so emptiness is rejected explicitly.
func (m *MsgDeployLiquidity) ValidateBasic() error {
	if _, err := sdk.AccAddressFromBech32(m.Authority); err != nil {
		return errorsmod.Wrapf(sdkerrors.ErrInvalidAddress, "invalid authority address (%s)", err)
	}
	if m.Amount.Empty() {
		return errorsmod.Wrap(sdkerrors.ErrInvalidCoins, "amount is empty")
	}
	// A coin decoded without an amount holds a nil Int, on which Validate panics.
	for _, coin := range m.Amount {
		if coin.Amount.IsNil() {
			return errorsmod.Wrapf(sdkerrors.ErrInvalidCoins, "nil amount for denom %q", coin.Denom)
		}
	}
	if err := m.Amount.Validate(); err != nil {
		return errorsmod.Wrap(sdkerrors.ErrInvalidCoins, err.Error())
	}
	return nil
}
