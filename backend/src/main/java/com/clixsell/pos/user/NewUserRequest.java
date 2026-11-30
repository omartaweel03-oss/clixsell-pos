package com.clixsell.pos.user;

/** Data for a new Store Admin or Cashier account. The e-mail is optional (V9). */
public record NewUserRequest(String username, String fullName, String password, String email) {

    public NewUserRequest(String username, String fullName, String password) {
        this(username, fullName, password, null);
    }
}
