package keeper

import (
	"github.com/CosmWasm/wasmd/x/bridgeliquidity/types"
)

// Keeper has no store: the undeployed liquidity is the module account's bank balance.
type Keeper struct {
	bankKeeper types.BankKeeper
	// authority is the only account allowed to deploy liquidity.
	authority string
	// bridgeAddress is the only recipient of deployed liquidity.
	bridgeAddress string
}

func NewKeeper(bankKeeper types.BankKeeper, authority, bridgeAddress string) Keeper {
	return Keeper{
		bankKeeper:    bankKeeper,
		authority:     authority,
		bridgeAddress: bridgeAddress,
	}
}
