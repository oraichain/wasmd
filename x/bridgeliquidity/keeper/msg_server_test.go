package keeper_test

import (
	"testing"
	"time"

	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/stretchr/testify/require"

	sdkmath "cosmossdk.io/math"

	sdk "github.com/cosmos/cosmos-sdk/types"
	sdkerrors "github.com/cosmos/cosmos-sdk/types/errors"
	authtypes "github.com/cosmos/cosmos-sdk/x/auth/types"
	banktypes "github.com/cosmos/cosmos-sdk/x/bank/types"
	govtypes "github.com/cosmos/cosmos-sdk/x/gov/types"
	"github.com/cosmos/cosmos-sdk/x/group"

	"github.com/CosmWasm/wasmd/app"
	"github.com/CosmWasm/wasmd/x/bridgeliquidity/keeper"
	"github.com/CosmWasm/wasmd/x/bridgeliquidity/types"
	txfeestypes "github.com/CosmWasm/wasmd/x/txfees/types"
)

var (
	moduleAddr = authtypes.NewModuleAddress(types.ModuleName)
	initial    = coins("orai", 1000).Add(sdk.NewInt64Coin("usdc", 50))
)

func coins(denom string, amount int64) sdk.Coins {
	return sdk.NewCoins(sdk.NewInt64Coin(denom, amount))
}

func setup(t *testing.T) (*app.WasmApp, sdk.Context) {
	t.Helper()
	app.SetSDKConfig()
	a := app.Setup(t)
	ctx := a.NewContextLegacy(false, cmtproto.Header{Height: 1, Time: time.Now().UTC()})
	require.NoError(t, a.FundModuleAccount(ctx, types.ModuleName, initial))
	return a, ctx
}

func TestDeployLiquidity(t *testing.T) {
	a, parent := setup(t) // sets the bech32 prefix; must precede any address String()
	foundation := txfeestypes.FoundationGroupPolicyAddress
	gov := authtypes.NewModuleAddress(govtypes.ModuleName).String()

	specs := map[string]struct {
		authority string
		amount    sdk.Coins
		expErr    error
	}{
		"single denom":       {foundation, coins("orai", 400), nil},
		"multiple denoms":    {foundation, initial, nil},
		"gov not authorized": {gov, coins("orai", 1), govtypes.ErrInvalidSigner},
		"bad authority":      {"invalid", coins("orai", 1), sdkerrors.ErrInvalidAddress},
		"empty":              {foundation, sdk.Coins{}, sdkerrors.ErrInvalidCoins},
		"zero":               {foundation, sdk.Coins{{Denom: "orai", Amount: sdkmath.ZeroInt()}}, sdkerrors.ErrInvalidCoins},
		"negative":           {foundation, sdk.Coins{{Denom: "orai", Amount: sdkmath.NewInt(-1)}}, sdkerrors.ErrInvalidCoins},
		"duplicate denom":    {foundation, sdk.Coins{sdk.NewInt64Coin("orai", 1), sdk.NewInt64Coin("orai", 1)}, sdkerrors.ErrInvalidCoins},
		"nil amount":         {foundation, sdk.Coins{{Denom: "orai"}}, sdkerrors.ErrInvalidCoins},
		"exceeds balance":    {foundation, coins("orai", 1001), sdkerrors.ErrInsufficientFunds},
		"one denom missing":  {foundation, sdk.NewCoins(sdk.NewInt64Coin("orai", 1), sdk.NewInt64Coin("usdc", 51)), sdkerrors.ErrInsufficientFunds},
	}
	bridge := sdk.MustAccAddressFromBech32(types.BridgeAddress)
	for name, spec := range specs {
		t.Run(name, func(t *testing.T) {
			ctx, _ := parent.CacheContext()
			supply := a.BankKeeper.GetSupply(ctx, "orai")

			_, err := keeper.NewMsgServerImpl(a.BridgeLiquidityKeeper).DeployLiquidity(ctx, &types.MsgDeployLiquidity{
				Authority: spec.authority, Amount: spec.amount,
			})
			if spec.expErr != nil {
				require.ErrorIs(t, err, spec.expErr)
				require.True(t, a.BankKeeper.GetAllBalances(ctx, bridge).IsZero())
				return
			}
			require.NoError(t, err)
			require.Equal(t, spec.amount, a.BankKeeper.GetAllBalances(ctx, bridge))
			require.True(t, initial.Sub(spec.amount...).Equal(a.BankKeeper.GetAllBalances(ctx, moduleAddr)))
			require.Equal(t, supply, a.BankKeeper.GetSupply(ctx, "orai"))

			events := ctx.EventManager().Events()
			last := events[len(events)-1]
			require.Equal(t, types.EventTypeDeployLiquidity, last.Type)
		})
	}
}

// The module account must be unable to mint, and must not accept MsgSend.
func TestModuleAccountRestrictions(t *testing.T) {
	a, ctx := setup(t)
	require.Empty(t, a.AccountKeeper.GetModuleAccount(ctx, types.ModuleName).GetPermissions())
	require.Panics(t, func() { _ = a.BankKeeper.MintCoins(ctx, types.ModuleName, coins("orai", 1)) })

	sender := sdk.AccAddress("sender______________")
	require.NoError(t, a.FundAccount(ctx, sender, coins("orai", 10)))
	msg := banktypes.NewMsgSend(sender, moduleAddr, coins("orai", 1))
	_, err := a.MsgServiceRouter().Handler(msg)(ctx, msg)
	require.ErrorIs(t, err, sdkerrors.ErrUnauthorized)
}

// Exercises the production path: a 4-of-6 x/group proposal executing the msg. The
// first policy on any chain gets the foundation address, as it did on mainnet.
func TestDeployLiquidityThroughGroupProposal(t *testing.T) {
	a, ctx := setup(t)

	members := make([]group.MemberRequest, 6)
	addrs := make([]string, 6)
	for i := range members {
		addr := make(sdk.AccAddress, 20)
		addr[0] = byte(i + 1)
		require.NoError(t, a.FundAccount(ctx, addr, coins("orai", 1)))
		addrs[i] = addr.String()
		members[i] = group.MemberRequest{Address: addrs[i], Weight: "1"}
	}
	create := &group.MsgCreateGroupWithPolicy{Admin: addrs[0], Members: members, GroupPolicyAsAdmin: true}
	require.NoError(t, create.SetDecisionPolicy(group.NewThresholdDecisionPolicy("4", 24*time.Hour, 0)))
	res, err := a.GroupKeeper.CreateGroupWithPolicy(ctx, create)
	require.NoError(t, err)
	require.Equal(t, txfeestypes.FoundationGroupPolicyAddress, res.GroupPolicyAddress)

	proposal, err := group.NewMsgSubmitProposal(res.GroupPolicyAddress, addrs[:1], []sdk.Msg{
		&types.MsgDeployLiquidity{Authority: res.GroupPolicyAddress, Amount: coins("orai", 400)},
	}, "", group.Exec_EXEC_UNSPECIFIED, "deploy", "deploy liquidity")
	require.NoError(t, err)
	submitted, err := a.GroupKeeper.SubmitProposal(ctx, proposal)
	require.NoError(t, err)

	bridge := sdk.MustAccAddressFromBech32(types.BridgeAddress)
	for i, voter := range addrs[:4] {
		require.True(t, a.BankKeeper.GetAllBalances(ctx, bridge).IsZero(), "executed after %d votes", i)
		_, err := a.GroupKeeper.Vote(ctx, &group.MsgVote{
			ProposalId: submitted.ProposalId, Voter: voter, Option: group.VOTE_OPTION_YES, Exec: group.Exec_EXEC_TRY,
		})
		require.NoError(t, err)
	}
	require.Equal(t, coins("orai", 400), a.BankKeeper.GetAllBalances(ctx, bridge))
}
