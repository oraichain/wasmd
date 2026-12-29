package v05018

import (
	"context"
	"fmt"

	sdkmath "cosmossdk.io/math"
	storetypes "cosmossdk.io/store/types"
	upgradetypes "cosmossdk.io/x/upgrade/types"

	"github.com/cosmos/cosmos-sdk/codec"
	sdk "github.com/cosmos/cosmos-sdk/types"
	"github.com/cosmos/cosmos-sdk/types/module"
	authtypes "github.com/cosmos/cosmos-sdk/x/auth/types"
	minttypes "github.com/cosmos/cosmos-sdk/x/mint/types"

	"github.com/CosmWasm/wasmd/app/upgrades"
	bridgeliquiditytypes "github.com/CosmWasm/wasmd/x/bridgeliquidity/types"
)

const (
	// UpgradeName defines the on-chain upgrade name
	UpgradeName = "v0.50.18"

	// LiquidityDenom is the denom of the liquidity provisioned by this upgrade.
	LiquidityDenom = "orai"
)

// LiquidityAmount is the one-off amount (base units, 6 decimals) provisioned to the
// bridgeliquidity module account. It represents the ORAI that already exists on other
// chains and is to be migrated to Oraichain:
//
//	BNB Chain  1,100,000 ORAI
//	Ethereum   2,700,000 ORAI
//	total      3,800,000 ORAI
const LiquidityAmount int64 = 3_800_000_000_000

// Upgrade introduces x/bridgeliquidity. The module has no KV store, so there are
// no store upgrades.
var Upgrade = upgrades.Upgrade{
	UpgradeName:          UpgradeName,
	CreateUpgradeHandler: CreateUpgradeHandler,
	StoreUpgrades: storetypes.StoreUpgrades{
		Added:   []string{},
		Deleted: []string{},
	},
}

func CreateUpgradeHandler(
	mm upgrades.ModuleManager,
	configurator module.Configurator,
	ak *upgrades.AppKeepers,
	_ map[string]*storetypes.KVStoreKey,
	_ codec.BinaryCodec,
) upgradetypes.UpgradeHandler {
	return func(goCtx context.Context, _ upgradetypes.Plan, fromVM module.VersionMap) (module.VersionMap, error) {
		ctx := sdk.UnwrapSDKContext(goCtx)
		ctx.Logger().Info("starting upgrade", "upgrade_name", UpgradeName)

		_, alreadyInitialized := fromVM[bridgeliquiditytypes.ModuleName]

		migrationRes, err := mm.RunMigrations(ctx, configurator, fromVM)
		if err != nil {
			return nil, err
		}

		// Provision only when the module is being introduced. x/upgrade already refuses
		// to run a completed upgrade again; this keeps it one-off regardless.
		if alreadyInitialized {
			ctx.Logger().Info("bridgeliquidity already initialized, skip provisioning")
		} else if err := provisionBridgeLiquidity(ctx, ak); err != nil {
			return nil, fmt.Errorf("%s: %w", UpgradeName, err)
		}

		ctx.Logger().Info("completed upgrade", "upgrade_name", UpgradeName)
		return migrationRes, nil
	}
}

// provisionBridgeLiquidity issues the native representation of the ORAI living on
// other chains and places it in the bridgeliquidity module account. This increases
// the native bank supply. The coins are issued through the x/mint module account,
// which already holds the Minter permission, so that bridgeliquidity never needs it.
func provisionBridgeLiquidity(ctx sdk.Context, ak *upgrades.AppKeepers) error {
	coins := sdk.NewCoins(sdk.NewCoin(LiquidityDenom, sdkmath.NewInt(LiquidityAmount)))
	ensureModuleAccount(ctx, ak)

	if err := ak.BankKeeper.MintCoins(ctx, minttypes.ModuleName, coins); err != nil {
		return fmt.Errorf("provision bridge liquidity: %w", err)
	}
	if err := ak.BankKeeper.SendCoinsFromModuleToModule(ctx, minttypes.ModuleName, bridgeliquiditytypes.ModuleName, coins); err != nil {
		return fmt.Errorf("fund bridgeliquidity module: %w", err)
	}

	ctx.Logger().Info("provisioned bridge liquidity", "amount", coins.String())
	return nil
}

// ensureModuleAccount replaces a regular account living at the module address.
//
// The address is predictable and not blocked before this upgrade, so anyone can
// create an account there by sending it dust. GetModuleAccount panics on such an
// account, which would halt the chain. Nobody holds a key for the address, so only
// the account number needs to be kept. Any balance stays in the module account.
func ensureModuleAccount(ctx sdk.Context, ak *upgrades.AppKeepers) {
	addr := authtypes.NewModuleAddress(bridgeliquiditytypes.ModuleName)
	acc := ak.AccountKeeper.GetAccount(ctx, addr)
	if acc == nil {
		return // created by GetModuleAccount on first use
	}
	if _, ok := acc.(sdk.ModuleAccountI); ok {
		return
	}

	base := authtypes.NewBaseAccount(addr, nil, acc.GetAccountNumber(), acc.GetSequence())
	ak.AccountKeeper.SetModuleAccount(ctx, authtypes.NewModuleAccount(base, bridgeliquiditytypes.ModuleName))
	ctx.Logger().Info("converted pre-existing account to module account", "address", addr.String())
}
