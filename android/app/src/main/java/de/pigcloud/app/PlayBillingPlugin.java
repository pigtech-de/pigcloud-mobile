package de.pigcloud.app;

import com.android.billingclient.api.BillingClient;
import com.android.billingclient.api.BillingClientStateListener;
import com.android.billingclient.api.BillingFlowParams;
import com.android.billingclient.api.BillingResult;
import com.android.billingclient.api.PendingPurchasesParams;
import com.android.billingclient.api.ProductDetails;
import com.android.billingclient.api.Purchase;
import com.android.billingclient.api.PurchasesUpdatedListener;
import com.android.billingclient.api.QueryProductDetailsParams;
import com.android.billingclient.api.QueryPurchasesParams;
import com.getcapacitor.JSArray;
import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import org.json.JSONException;

@CapacitorPlugin(name = "PlayBilling")
public class PlayBillingPlugin extends Plugin implements PurchasesUpdatedListener {

    private static final int MAX_PRODUCTS = 10;

    private final Map<String, ProductDetails> details = new ConcurrentHashMap<>();
    private final List<Queued> waiting = new ArrayList<>();
    private BillingClient client;
    private boolean connecting;
    private PluginCall purchaseCall;
    private String purchaseProductId;

    @Override
    public void load() {
        client = BillingClient.newBuilder(getContext())
            .setListener(this)
            .enablePendingPurchases(PendingPurchasesParams.newBuilder().enableOneTimeProducts().build())
            .enableAutoServiceReconnection()
            .build();
    }

    @Override
    protected void handleOnDestroy() {
        if (client != null) {
            client.endConnection();
        }
        super.handleOnDestroy();
    }

    private record Queued(PluginCall call, Runnable action) {}

    private void whenReady(PluginCall call, Runnable action) {
        if (client.isReady()) {
            action.run();
            return;
        }
        synchronized (waiting) {
            waiting.add(new Queued(call, action));
            if (connecting) {
                return;
            }
            connecting = true;
        }
        client.startConnection(new BillingClientStateListener() {
            @Override
            public void onBillingSetupFinished(BillingResult result) {
                drainWaiting(result);
            }

            @Override
            public void onBillingServiceDisconnected() {
                drainWaiting(BillingResult.newBuilder()
                    .setResponseCode(BillingClient.BillingResponseCode.SERVICE_DISCONNECTED)
                    .setDebugMessage("Google Play disconnected")
                    .build());
            }
        });
    }

    private void drainWaiting(BillingResult result) {
        List<Queued> queued;
        synchronized (waiting) {
            connecting = false;
            queued = new ArrayList<>(waiting);
            waiting.clear();
        }
        boolean ready = result.getResponseCode() == BillingClient.BillingResponseCode.OK;
        for (Queued entry : queued) {
            if (ready) {
                entry.action().run();
            } else if (isPurchase(entry.call())) {
                finishPurchase(null, result);
            } else {
                entry.call().reject(result.getDebugMessage(), reason(result.getResponseCode()));
            }
        }
    }

    private synchronized boolean isPurchase(PluginCall call) {
        return call == purchaseCall;
    }

    @PluginMethod
    public void products(PluginCall call) {
        JSArray ids = call.getArray("productIds");
        List<QueryProductDetailsParams.Product> wanted = new ArrayList<>();
        try {
            for (int i = 0; ids != null && i < ids.length() && i < MAX_PRODUCTS; i++) {
                wanted.add(QueryProductDetailsParams.Product.newBuilder()
                    .setProductId(ids.getString(i))
                    .setProductType(BillingClient.ProductType.SUBS)
                    .build());
            }
        } catch (JSONException e) {
            call.reject("productIds must be strings", "invalid_request");
            return;
        }
        if (wanted.isEmpty()) {
            call.reject("productIds is empty", "invalid_request");
            return;
        }
        QueryProductDetailsParams params = QueryProductDetailsParams.newBuilder().setProductList(wanted).build();
        whenReady(call, () -> client.queryProductDetailsAsync(params, (result, response) -> {
            if (result.getResponseCode() != BillingClient.BillingResponseCode.OK) {
                call.reject(result.getDebugMessage(), reason(result.getResponseCode()));
                return;
            }
            JSArray products = new JSArray();
            for (ProductDetails product : response.getProductDetailsList()) {
                details.put(product.getProductId(), product);
                products.put(describe(product));
            }
            JSObject out = new JSObject();
            out.put("products", products);
            call.resolve(out);
        }));
    }

    private static JSObject describe(ProductDetails product) {
        JSArray offers = new JSArray();
        List<ProductDetails.SubscriptionOfferDetails> all = product.getSubscriptionOfferDetails();
        for (ProductDetails.SubscriptionOfferDetails offer : all != null ? all : Collections.<ProductDetails.SubscriptionOfferDetails>emptyList()) {
            List<ProductDetails.PricingPhase> phases = offer.getPricingPhases().getPricingPhaseList();
            if (offer.getOfferId() != null || phases.isEmpty()) {
                continue;
            }
            ProductDetails.PricingPhase recurring = phases.get(phases.size() - 1);
            JSObject entry = new JSObject();
            entry.put("basePlanId", offer.getBasePlanId());
            entry.put("price", recurring.getFormattedPrice());
            entry.put("priceMicros", recurring.getPriceAmountMicros());
            entry.put("currency", recurring.getPriceCurrencyCode());
            entry.put("period", recurring.getBillingPeriod());
            offers.put(entry);
        }
        JSObject out = new JSObject();
        out.put("productId", product.getProductId());
        out.put("offers", offers);
        return out;
    }

    @PluginMethod
    public void purchase(PluginCall call) {
        String productId = call.getString("productId");
        String basePlanId = call.getString("basePlanId");
        String accountId = call.getString("accountId");
        String oldPurchaseToken = call.getString("oldPurchaseToken");
        String oldProductId = call.getString("oldProductId");
        ProductDetails product = productId != null ? details.get(productId) : null;
        String offerToken = product != null ? baseOfferToken(product, basePlanId) : null;
        boolean replacing = oldPurchaseToken != null && !oldPurchaseToken.isEmpty();
        if (offerToken == null || accountId == null || accountId.isEmpty() || (replacing && (oldProductId == null || oldProductId.isEmpty()))) {
            call.reject("Unknown product or plan, or no account id", "invalid_request");
            return;
        }
        synchronized (this) {
            if (purchaseCall != null) {
                call.reject("A purchase is already open", "busy");
                return;
            }
            purchaseCall = call;
            purchaseProductId = productId;
        }
        BillingFlowParams.ProductDetailsParams.Builder item = BillingFlowParams.ProductDetailsParams.newBuilder()
            .setProductDetails(product)
            .setOfferToken(offerToken);
        BillingFlowParams.Builder flow = BillingFlowParams.newBuilder().setObfuscatedAccountId(accountId);
        if (replacing) {
            item.setSubscriptionProductReplacementParams(BillingFlowParams.ProductDetailsParams.SubscriptionProductReplacementParams.newBuilder()
                .setOldProductId(oldProductId)
                .setReplacementMode(BillingFlowParams.ProductDetailsParams.SubscriptionProductReplacementParams.ReplacementMode.WITH_TIME_PRORATION)
                .build());
            flow.setSubscriptionUpdateParams(BillingFlowParams.SubscriptionUpdateParams.newBuilder().setOldPurchaseToken(oldPurchaseToken).build());
        }
        flow.setProductDetailsParamsList(Collections.singletonList(item.build()));
        BillingFlowParams params = flow.build();
        whenReady(call, () -> getActivity().runOnUiThread(() -> {
            BillingResult result = client.launchBillingFlow(getActivity(), params);
            if (result.getResponseCode() != BillingClient.BillingResponseCode.OK) {
                finishPurchase(null, result);
            }
        }));
    }

    private static String baseOfferToken(ProductDetails product, String basePlanId) {
        List<ProductDetails.SubscriptionOfferDetails> all = product.getSubscriptionOfferDetails();
        if (all == null || basePlanId == null) {
            return null;
        }
        for (ProductDetails.SubscriptionOfferDetails offer : all) {
            if (offer.getOfferId() == null && basePlanId.equals(offer.getBasePlanId())) {
                return offer.getOfferToken();
            }
        }
        return null;
    }

    @Override
    public void onPurchasesUpdated(BillingResult result, List<Purchase> purchases) {
        Purchase match = null;
        String productId;
        synchronized (this) {
            productId = purchaseProductId;
        }
        if (result.getResponseCode() == BillingClient.BillingResponseCode.OK && purchases != null && productId != null) {
            for (Purchase purchase : purchases) {
                if (purchase.getProducts().contains(productId)) {
                    match = purchase;
                }
            }
        }
        finishPurchase(match, result);
    }

    private void finishPurchase(Purchase purchase, BillingResult result) {
        PluginCall call;
        synchronized (this) {
            call = purchaseCall;
            purchaseCall = null;
            purchaseProductId = null;
        }
        if (call == null) {
            return;
        }
        if (purchase == null) {
            int code = result.getResponseCode();
            call.reject(result.getDebugMessage(), code == BillingClient.BillingResponseCode.OK ? "error" : reason(code));
            return;
        }
        JSObject out = new JSObject();
        out.put("purchaseToken", purchase.getPurchaseToken());
        out.put("pending", purchase.getPurchaseState() == Purchase.PurchaseState.PENDING);
        call.resolve(out);
    }

    @PluginMethod
    public void owned(PluginCall call) {
        QueryPurchasesParams params = QueryPurchasesParams.newBuilder().setProductType(BillingClient.ProductType.SUBS).build();
        whenReady(call, () -> client.queryPurchasesAsync(params, (result, purchases) -> {
            if (result.getResponseCode() != BillingClient.BillingResponseCode.OK) {
                call.reject(result.getDebugMessage(), reason(result.getResponseCode()));
                return;
            }
            JSArray owned = new JSArray();
            for (Purchase purchase : purchases) {
                if (purchase.getPurchaseState() != Purchase.PurchaseState.PURCHASED) {
                    continue;
                }
                JSObject entry = new JSObject();
                entry.put("productId", purchase.getProducts().isEmpty() ? null : purchase.getProducts().get(0));
                entry.put("purchaseToken", purchase.getPurchaseToken());
                entry.put("acknowledged", purchase.isAcknowledged());
                entry.put("accountId", purchase.getAccountIdentifiers() != null ? purchase.getAccountIdentifiers().getObfuscatedAccountId() : null);
                owned.put(entry);
            }
            JSObject out = new JSObject();
            out.put("purchases", owned);
            call.resolve(out);
        }));
    }

    private static String reason(int code) {
        switch (code) {
            case BillingClient.BillingResponseCode.USER_CANCELED:
                return "user_canceled";
            case BillingClient.BillingResponseCode.ITEM_ALREADY_OWNED:
                return "already_owned";
            case BillingClient.BillingResponseCode.ITEM_UNAVAILABLE:
                return "item_unavailable";
            case BillingClient.BillingResponseCode.BILLING_UNAVAILABLE:
            case BillingClient.BillingResponseCode.FEATURE_NOT_SUPPORTED:
                return "billing_unavailable";
            case BillingClient.BillingResponseCode.NETWORK_ERROR:
            case BillingClient.BillingResponseCode.SERVICE_UNAVAILABLE:
            case BillingClient.BillingResponseCode.SERVICE_DISCONNECTED:
                return "network_error";
            default:
                return "error";
        }
    }
}
