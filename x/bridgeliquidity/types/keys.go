package types

const (
	// ModuleName defines the module name. It also determines the address of the
	// module account holding the undeployed liquidity.
	ModuleName = "bridgeliquidity"

	// BridgeAddress is the CW20-ICS20 bridge contract, the only account that
	// liquidity can be deployed to. It is deliberately not a parameter, so that
	// MsgDeployLiquidity cannot send anywhere else. Migrating the contract keeps
	// its address; moving to a new contract needs a chain upgrade.
	BridgeAddress = "orai195269awwnt5m6c843q6w7hp8rt0k7syfu9de4h0wz384slshuzps8y7ccm"
)

const (
	EventTypeDeployLiquidity = "deploy_liquidity"

	AttributeKeyAuthority = "authority"
	AttributeKeyRecipient = "recipient"
)
