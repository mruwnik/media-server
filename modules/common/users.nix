{ config, lib, pkgs, ... }:

let
  cfg = config.ahiru.primaryUser;
in
{
  # Define options for primary user (so other modules can reference it)
  options.ahiru.primaryUser = {
    name = lib.mkOption {
      type = lib.types.str;
      default = "dan";
      description = "Primary user name";
    };
    uid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = "Primary user UID";
    };
    email = lib.mkOption {
      type = lib.types.str;
      default = "me@ahiru.pl";
      description = "Primary user email";
    };
    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN/7ZMH3Q2QQQFD6Ugtv8Lii2WTdYV3GM0aYa5Bu+Bvw me@ahiru.pl"
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQDYK1pFIEr2bfNt7Ws7DIz05xnNXP5lPxc+dbN0+WPesyZRTcz9AuDq7d6uG/hcSk9qKKlZ6rImz9+g2EQSswTB3D08kaCsky3cXi3RHfWfzAmDJBBRpC8ZnZZypVaaXWEzNAx2g6JvHDRUfyDzUcRlrVoWnyveIzz+o/R52mdenC0+ynNwAs/an4V6mblrSwHQPbZJhFWnA5A53bkc3znGl7JTkQkq2rSr4WQymbhe/ZyND9/CIFoOXTuvKfuNu7YQ70qjLBmaKZMxAY+XTzPAnzziOW9AIZaWRf6ddufIq7+7VOm/f6nYOjDVQGgsUAkOuENUHyjjSfNO2FH98C9PnyQtic84Y7HFD0K+saPTck1+sFSSpHdXzo0AWRPGwtz1zvAEBqJorY6Cesw4iBcn2Z+JR3OA8We3Pi4EmPuYb9jn4uGYMKYKL+o+yVEhfjh47MY2cNSiSaQB1hfr/PvpQOinVohM/xkjPuoxEEXe1KHNoq+NOgD5SPfpzjpw0TkR52gDNO8fN3MkAB+tsna8B6cn1uB0+FV6kK8BdLKwDA6oVCZDYZDiuGlPLj3Q+Hdq3wCreuPjCxzhwehB41qKDv1KFQycQJQv9wbeUJbxLtZXJ4Iu1kI45Ui3D2agFMT3CrGepUOMLaztI3gbE5lxgBvGPxhExaioe0ciRSB7eQ== tojad99@gmail.com"
        "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAb+BPFNvRoyooz3MHOgs3JwdpNBS3jmS37R3hD9+zIFMUzfEgZtL4VjyZZZr2bYtqFtkbOi8cNfxOc3iCqv/CXQQp321zZx0Fu/+engkE3UGYcwSmJEV1N3+1dlamckupdmKNB0WinJWF/gIXFrsXdOmTG8bnCeVVCjycldfE8LxROr7I7X1jgq4Afo3OfS4Mmr/bOyVkyEaqw4GXTMr+dAUClq1o9dNJukN1Y2QbRFrEpm3jvELQNoKsnLhnVyDXHeJt8Zw8pTYa9C8Jb05s2S7Xil42KY5BwgJUOFuUldn/ifKkhNnyTX1StekOrkh1LzQDT3kwGw46xWqNMoeo0wyHh1YJreIF6JBIMCuZ3+IqUgWa6EgMdf95JT6hDeJsleHBR0Qgj03d2eiTMqZCvR0Xi0qzWnTVgwe3ACudp6H0a0aUEhTS1TrWCII+iu3i6H46Ym0QHITB9awNiJ9M8rggGcXHUoaCSqdDwitL11zPbBKFZkH8/YsAnmKbYZzo6Ql+i06VeLgDGmDAwkhT2tpuoxWPoV6+RH/2qK+D39osWuPS9mePhn99V1atgVHvawLmxDikKjKTsauoFbDTTb2uspLjtkj1EJR0JZrtqMoi1r5WPbhEuWkF3BKIfh9Ik13Dn1WEdkrZNTsgEraWlhbnGS5WmeFpbWBvdJnF7k2J8094iCDFS6LBUvRqM0srS5zMgpEtLn+emhLXTr/UrpwWZnI/6F6fLwFY7l2cyHnH799CJLvOebYmHbNNVsB/L2P00CInpdDcW/mtPuE6RO2WlS7TLpB+CZx8f4CRtiaJRphMbn8rIGUuF7nWgChWUG+RmiHQhCSoPWLGR3ggHaClnT8GDrHeG43A+Qf654hPSjCn/wBPtReeodtX0kWkSi7jePmiQx8tJCNVwS879uoqtr+psbVfX4zn2yaT2t/li8Urt3pgn2mzGjbFxPGeGsmw01MaBb+2q48vdle/BxpUKwMs1GodEr+Hsy5o+JZU0KV4dlt+/GpauBIx4Cja+8LqH3r4Fkle/Wm/5ik2MLdlvTfel8gpAzuT/rMJpmnyLWP3QGC31qzHFM2t39B2isRD1ylqaR4AS27x55HrYidsh2rl62h5ew6Px1X9DPmARQZom53kZsoji++jnfxYRl5c32cq+FmsKQfi8AqkIJRYiKDqRiKm5MsZTReqn8hurI55sXthq7YIF/MNtuPKm8WWJo0dv9mALpWMOddKbd3Sb0lNam2xs7VwDe7BwLBmXakPi9/XLMceMBuvjDUNGoSaXRIWopwwAYUDTN7vfmNJdrs9E5cG4X7RME7WcSHpr+IR9YH9hNkQeQWDP0+tZwqwvzzEkzc+tM0pvWasViiMw7hkcK6xWfLddvW5fY7HQPKnODtOar7KnSo+/moUbXRpSuLoepD6rJY5Svic3VAhideqK+zi4Mpgub9EoGYFNHiL49vChdg+YnJkuJoR7znhpRiWE0ZhFzAS+ZFC1pVf7iEZlPsQ+biFJrIcH3VQoLCFDaUVGhyabrakedi9YwvARtqlnnXBn6op5fCDDndHl/BdFtEl5pk2Z6DdXC4DIGnPmhmY6mIEz/MS1G1luPeTGncR7ROq22uggQDHq3bYY73NJvozD7VWOMAYv09D/HuI4b8Omu8ivjRNMpY95XhIM3AAkjlevmnDyQ1jw0/kEqvQEd3oUsIIVqrxwfxSq0W6yAj5hb/zlKMu//RcRL1XBW8G89HZsBb9GdNONKA8k5oRccScZcN7JsXBE2wQLk3dqzbJrSO3sLE914ca dan@laptop-2026-12-07"
      ];
      description = "SSH authorized keys for primary user";
    };
  };

  config = {
    # Main user
    users.users.${cfg.name} = {
      isNormalUser = true;
      uid = cfg.uid;
      extraGroups = [ "wheel" "torrents" ];
      openssh.authorizedKeys.keys = cfg.authorizedKeys;
    };

    # Additional users for Samba access
    users.users.nadia = {
      isNormalUser = true;
      uid = 1002;
      description = "Nadia";
    };

    users.users.rumun = {
      isNormalUser = true;
      uid = 1003;
      description = "Rumun";
    };

    # Passwordless sudo for wheel
    security.sudo.wheelNeedsPassword = false;

    # Service users will be added by their respective modules:
    # - calibre (calibre-web)
    # - torrents (rtorrent)
    # - radicale
    # - git (git.nix: SSH-only git-shell behind git.ahiru.pl, no web UI)
  };
}
