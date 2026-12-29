package v05018_test

import (
	"testing"
	"time"

	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/stretchr/testify/require"

	"cosmossdk.io/core/header"
	sdkmath "cosmossdk.io/math"
	upgradetypes "cosmossdk.io/x/upgrade/types"

	sdk "github.com/cosmos/cosmos-sdk/types"
	"github.com/cosmos/cosmos-sdk/types/module"
	authtypes "github.com/cosmos/cosmos-sdk/x/auth/types"
	vestingtypes "github.com/cosmos/cosmos-sdk/x/auth/vesting/types"

	"github.com/CosmWasm/wasmd/app"
	v05018 "github.com/CosmWasm/wasmd/app/upgrades/v05018"
	bridgeliquiditytypes "github.com/CosmWasm/wasmd/x/bridgeliquidity/types"
)

var moduleAddr = authtypes.NewModuleAddress(bridgeliquiditytypes.ModuleName)

func setup(t *testing.T) (*app.WasmApp, sdk.Context) {
	t.Helper()
	app.SetSDKConfig()
	a := app.Setup(t)
	return a, a.NewContextLegacy(false, cmtproto.Header{Height: 2, Time: time.Now().UTC()})
}

// sendDust bypasses the blocked-address check, which the old binary does not have
// for this address.
func sendDust(t *testing.T, a *app.WasmApp, ctx sdk.Context, dust sdk.Coins) {
	t.Helper()
	sender := sdk.AccAddress("sender______________")
	require.NoError(t, a.FundAccount(ctx, sender, dust))
	require.NoError(t, a.BankKeeper.SendCoins(ctx, sender, moduleAddr, dust))
}

func runUpgrade(a *app.WasmApp, ctx sdk.Context) (module.VersionMap, error) {
	keepers := a.GetUpgradeKeepers()
	fromVM := a.ModuleManager.GetVersionMap()
	delete(fromVM, bridgeliquiditytypes.ModuleName) // new in this upgrade
	configurator := module.NewConfigurator(a.AppCodec(), a.MsgServiceRouter(), a.GRPCQueryRouter())
	handler := v05018.CreateUpgradeHandler(a.ModuleManager, configurator, &keepers, nil, nil)
	return handler(ctx, upgradetypes.Plan{}, fromVM)
}

func TestUpgradeProvisionsLiquidity(t *testing.T) {
	dust := sdk.NewCoins(sdk.NewInt64Coin(v05018.LiquidityDenom, 1))

	specs := map[string]struct {
		prepare func(*testing.T, *app.WasmApp, sdk.Context)
		dust    int64
	}{
		"fresh address": {prepare: func(*testing.T, *app.WasmApp, sdk.Context) {}},
		"address dusted before upgrade": {dust: 1, prepare: func(t *testing.T, a *app.WasmApp, ctx sdk.Context) {
			a.AccountKeeper.SetAccount(ctx, a.AccountKeeper.NewAccount(ctx, authtypes.NewBaseAccountWithAddress(moduleAddr)))
			sendDust(t, a, ctx, dust)
		}},
		"vesting account created before upgrade": {dust: 1, prepare: func(t *testing.T, a *app.WasmApp, ctx sdk.Context) {
			vesting, err := vestingtypes.NewPermanentLockedAccount(authtypes.NewBaseAccountWithAddress(moduleAddr), dust)
			require.NoError(t, err)
			a.AccountKeeper.SetAccount(ctx, a.AccountKeeper.NewAccount(ctx, vesting))
			sendDust(t, a, ctx, dust)
		}},
	}
	for name, spec := range specs {
		t.Run(name, func(t *testing.T) {
			a, ctx := setup(t)
			spec.prepare(t, a, ctx)
			before := a.AccountKeeper.GetAccount(ctx, moduleAddr)
			supply := a.BankKeeper.GetSupply(ctx, v05018.LiquidityDenom)

			vm, err := runUpgrade(a, ctx)
			require.NoError(t, err)
			require.Contains(t, vm, bridgeliquiditytypes.ModuleName)

			require.Equal(t, v05018.LiquidityAmount+spec.dust, a.BankKeeper.SpendableCoins(ctx, moduleAddr).AmountOf(v05018.LiquidityDenom).Int64())
			require.Equal(t, supply.AddAmount(sdkmath.NewInt(v05018.LiquidityAmount)), a.BankKeeper.GetSupply(ctx, v05018.LiquidityDenom))

			acc := a.AccountKeeper.GetModuleAccount(ctx, bridgeliquiditytypes.ModuleName)
			require.Empty(t, acc.GetPermissions())
			if before != nil {
				require.Equal(t, before.GetAccountNumber(), acc.GetAccountNumber())
			}
		})
	}
}

// After the upgrade there must be no way to issue the liquidity again.
func TestUpgradeCannotRunTwice(t *testing.T) {
	a, ctx := setup(t)
	// x/upgrade records the completion height from HeaderInfo, as set by FinalizeBlock.
	ctx = ctx.WithHeaderInfo(header.Info{Height: ctx.BlockHeight(), Time: ctx.BlockTime()})
	keepers := a.GetUpgradeKeepers()
	configurator := module.NewConfigurator(a.AppCodec(), a.MsgServiceRouter(), a.GRPCQueryRouter())
	handler := v05018.CreateUpgradeHandler(a.ModuleManager, configurator, &keepers, nil, nil)
	plan := upgradetypes.Plan{Name: v05018.UpgradeName, Height: ctx.BlockHeight()}

	// The version map before the upgrade does not know the module.
	fromVM := a.ModuleManager.GetVersionMap()
	delete(fromVM, bridgeliquiditytypes.ModuleName)
	vm, err := handler(ctx, plan, fromVM)
	require.NoError(t, err)
	supply := a.BankKeeper.GetSupply(ctx, v05018.LiquidityDenom)

	// Running the handler again does not change the supply.
	_, err = handler(ctx, plan, vm)
	require.NoError(t, err)
	require.Equal(t, supply, a.BankKeeper.GetSupply(ctx, v05018.LiquidityDenom))

	// Governance cannot schedule a completed upgrade again.
	a.UpgradeKeeper.SetUpgradeHandler(v05018.UpgradeName, handler)
	require.NoError(t, a.UpgradeKeeper.ApplyUpgrade(ctx, plan))
	require.Equal(t, supply, a.BankKeeper.GetSupply(ctx, v05018.LiquidityDenom))
	plan.Height += 100
	require.ErrorContains(t, a.UpgradeKeeper.ScheduleUpgrade(ctx, plan), "already been completed")

	// The module account itself cannot mint.
	require.Panics(t, func() {
		_ = a.BankKeeper.MintCoins(ctx, bridgeliquiditytypes.ModuleName, sdk.NewCoins(sdk.NewInt64Coin(v05018.LiquidityDenom, 1)))
	})
}

// Guards the released value: 1.1M (BNB Chain) + 2.7M (Ethereum) ORAI, 6 decimals.
func TestLiquidityAmount(t *testing.T) {
	require.Equal(t, int64((1_100_000+2_700_000)*1_000_000), v05018.LiquidityAmount)
}
