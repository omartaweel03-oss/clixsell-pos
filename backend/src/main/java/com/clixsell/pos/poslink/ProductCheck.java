package com.clixsell.pos.poslink;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.util.List;

/**
 * Read-only checks before a phone item is queued: the product belongs to the caller's store, the package
 * (if any) is an active package of that product, and the product is not out of stock. The desktop POS
 * checks stock again with its own cart rules before it adds anything.
 */
@Component
public class ProductCheck {

    public enum Result { OK, NOT_FOUND, PACKAGE_INVALID, OUT_OF_STOCK }

    private final JdbcTemplate db;

    public ProductCheck(JdbcTemplate db) {
        this.db = db;
    }

    public Result check(long storeId, long productId, Long packageId) {
        List<Integer> qty = db.queryForList(
                "SELECT quantity FROM products WHERE product_id = ? AND store_id = ?", Integer.class, productId, storeId);
        if (qty.isEmpty()) return Result.NOT_FOUND;
        int units = 1;
        if (packageId != null) {
            List<Integer> size = db.queryForList("SELECT units_per_package FROM product_packages "
                            + "WHERE package_id = ? AND product_id = ? AND store_id = ? AND active = 1",
                    Integer.class, packageId, productId, storeId);
            if (size.isEmpty()) return Result.PACKAGE_INVALID;
            units = size.get(0);
        }
        Integer q = qty.get(0);
        return q == null || q < units ? Result.OUT_OF_STOCK : Result.OK;
    }
}
