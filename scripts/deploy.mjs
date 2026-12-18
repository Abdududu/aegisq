// Deploy AegisQ to QMS Testnet and run a real on-chain demo.
// Usage: npm run build && node scripts/deploy.mjs
// Reads the testnet-only deployer key from .deployer.json (gitignored, 0600).
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { JsonRpcProvider, Wallet, NonceManager, ContractFactory, Contract, parseEther, formatEther } from "ethers";

const RPC = process.env.QMS_RPC || "https://rpc.testnet.qms.finance";
const CHAIN_ID = 19480n;

function artifact(name) {
  const path = `out/AegisQ.sol/${name}.json`;
  if (!existsSync(path)) throw new Error(`Missing ${path}. Run: forge build`);
  const json = JSON.parse(readFileSync(path, "utf8"));
  return { abi: json.abi, bytecode: json.bytecode.object };
}

async function main() {
  const keyFile = JSON.parse(readFileSync(".deployer.json", "utf8"));
  const provider = new JsonRpcProvider(RPC);
  const network = await provider.getNetwork();
  if (network.chainId !== CHAIN_ID) throw new Error(`Wrong chain ${network.chainId}, expected ${CHAIN_ID}`);
  const baseWallet = new Wallet(keyFile.privateKey, provider);
  const wallet = new NonceManager(baseWallet);
  wallet.address = baseWallet.address;
  const balance = await provider.getBalance(wallet.address);
  console.log("Deployer", wallet.address, "balance", formatEther(balance), "QMS");
  if (balance === 0n) {
    throw new Error(`Deployer has 0 QMS. Claim from https://faucet.testnet.qms.finance for ${wallet.address}`);
  }

  const txs = {};
  async function deploy(name, args = []) {
    const { abi, bytecode } = artifact(name);
    const factory = new ContractFactory(abi, bytecode, wallet);
    const contract = await factory.deploy(...args);
    const receipt = await contract.deploymentTransaction().wait();
    const address = await contract.getAddress();
    txs[`deploy${name}`] = receipt.hash;
    console.log(name, address, "tx", receipt.hash);
    return new Contract(address, abi, wallet);
  }

  const verifier = await deploy("ECDSAVerifier");
  const factory = await deploy("AegisAccountFactory");
  const demo = await deploy("DemoTarget");

  // Demo account: deployer is owner, two guardian addresses are derived
  // throwaway testnet identities (documented as such; replace in production).
  const guardian1 = Wallet.createRandom().address;
  const guardian2 = Wallet.createRandom().address;
  const salt = "0x" + "01".padStart(64, "0");
  const createTx = await factory.createAccount(
    wallet.address, [guardian1, guardian2], 2, await verifier.getAddress(), salt
  );
  const createReceipt = await createTx.wait();
  txs.createAccount = createReceipt.hash;
  const accountAddress = await factory.allAccounts(0);
  console.log("AegisAccount", accountAddress, "tx", createReceipt.hash);

  const account = new Contract(accountAddress, artifact("AegisAccount").abi, wallet);

  // Fund the account, register an AI-agent session key with a hard policy,
  // then let the agent key execute within policy. This is the core demo:
  // the agent can act, but only where and how much the owner allowed.
  const fundTx = await wallet.sendTransaction({ to: accountAddress, value: parseEther("0.5") });
  txs.fundAccount = (await fundTx.wait()).hash;
  console.log("Funded account 0.5 QMS", txs.fundAccount);

  const agent = Wallet.createRandom().connect(provider);
  const validUntil = Math.floor(Date.now() / 1000) + 7 * 24 * 3600;
  const addTx = await account.addSessionKey(
    agent.address, parseEther("0.05"), 0, validUntil, false, [await demo.getAddress()]
  );
  txs.addSessionKey = (await addTx.wait()).hash;
  console.log("Session key", agent.address, "limit 0.05 QMS, 7 days, allowlist DemoTarget", txs.addSessionKey);

  // Give the agent key a little gas money, then execute as the agent.
  const gasTx = await wallet.sendTransaction({ to: agent.address, value: parseEther("0.05") });
  txs.fundAgentGas = (await gasTx.wait()).hash;

  const demoIface = demo.interface;
  const pingData = demoIface.encodeFunctionData("ping", ["agent session key executed within policy"]);
  const accountAsAgent = account.connect(agent);
  const execTx = await accountAsAgent.execute(await demo.getAddress(), parseEther("0.01"), pingData);
  txs.agentExecute = (await execTx.wait()).hash;
  console.log("Agent executed via session key", txs.agentExecute);

  const remaining = await account.remainingAllowance(agent.address);
  const pings = await demo.pings();
  console.log("Remaining allowance", formatEther(remaining), "QMS; demo pings", pings.toString());

  const deployment = {
    network: "QMS Testnet",
    chainId: 19480,
    rpc: RPC,
    explorer: "https://testnet.qmsscan.io",
    deployedAt: new Date().toISOString(),
    deployer: wallet.address,
    contracts: {
      ECDSAVerifier: await verifier.getAddress(),
      AegisAccountFactory: await factory.getAddress(),
      DemoTarget: await demo.getAddress(),
      DemoAegisAccount: accountAddress,
    },
    demo: {
      owner: wallet.address,
      guardians: [guardian1, guardian2],
      guardianThreshold: 2,
      agentSessionKey: agent.address,
      sessionSpendLimitQMS: "0.05",
      sessionValidUntil: validUntil,
      remainingAllowanceQMS: formatEther(remaining),
    },
    transactions: txs,
  };
  writeFileSync("deployments/qms-testnet.json", JSON.stringify(deployment, null, 2));
  writeFileSync(
    "docs/config.js",
    `window.AEGISQ_CONFIG = ${JSON.stringify(deployment, null, 2)};\n`
  );
  console.log("Wrote deployments/qms-testnet.json and docs/config.js");
}

main().catch((err) => {
  console.error(err.message || err);
  process.exit(1);
});
