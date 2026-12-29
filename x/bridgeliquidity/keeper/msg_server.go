package keeper

import (
	"context"

	errorsmod "cosmossdk.io/errors"

	sdk "github.com/cosmos/cosmos-sdk/types"
	govtypes "github.com/cosmos/cosmos-sdk/x/gov/types"

	"github.com/CosmWasm/wasmd/x/bridgeliquidity/types"
)

type msgServer struct {
	Keeper
}

// NewMsgServerImpl returns an implementation of the MsgServer interface.
func NewMsgServerImpl(keeper Keeper) types.MsgServer {
	return &msgServer{Keeper: keeper}
}

// DeployLiquidity sends coins from the module account to the bridge contract.
func (k msgServer) DeployLiquidity(goCtx context.Context, msg *types.MsgDeployLiquidity) (*types.MsgDeployLiquidityResponse, error) {
	// ValidateBasic is not guaranteed to have run for msgs nested in a proposal.
	if err := msg.ValidateBasic(); err != nil {
		return nil, err
	}
	if k.authority != msg.Authority {
		return nil, errorsmod.Wrapf(govtypes.ErrInvalidSigner, "invalid authority; expected %s, got %s", k.authority, msg.Authority)
	}

	bridge, err := sdk.AccAddressFromBech32(k.bridgeAddress)
	if err != nil {
		return nil, errorsmod.Wrapf(err, "invalid bridge address %s", k.bridgeAddress)
	}

	if err := k.bankKeeper.SendCoinsFromModuleToAccount(goCtx, types.ModuleName, bridge, msg.Amount); err != nil {
		return nil, errorsmod.Wrap(err, "deploy liquidity")
	}

	sdk.UnwrapSDKContext(goCtx).EventManager().EmitEvent(sdk.NewEvent(
		types.EventTypeDeployLiquidity,
		sdk.NewAttribute(types.AttributeKeyAuthority, msg.Authority),
		sdk.NewAttribute(types.AttributeKeyRecipient, k.bridgeAddress),
		sdk.NewAttribute(sdk.AttributeKeyAmount, msg.Amount.String()),
	))

	return &types.MsgDeployLiquidityResponse{}, nil
}
