package com.clixsell.pos.ai;

import com.clixsell.pos.ai.match.ProductMatcher.CatalogItem;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Component;

import java.util.List;

/**
 * Reads the products of ONE store for matching: id, name, barcode, category, supplier, price and stock straight
 * from the database (the authoritative values), without images or cost prices. Read only.
 */
@Component
public class StoreCatalog {
    private final JdbcTemplate jdbc;

    public StoreCatalog(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    public List<CatalogItem> products(long storeId) {
        return jdbc.query("""
                select p.product_id, p.name, p.barcode, p.category, s.name as supplier, p.selling_price, p.quantity
                  from products p left join suppliers s on s.supplier_id = p.supplier_id
                 where p.store_id = ?
                """, (rs, i) -> new CatalogItem(rs.getLong(1), rs.getString(2), rs.getString(3), rs.getString(4),
                rs.getString(5), rs.getDouble(6), rs.getInt(7)), storeId);
    }
}
