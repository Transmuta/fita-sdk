<?php

declare(strict_types=1);

namespace App;

use Symfony\Component\Security\Core\User\UserInterface;

/** The test's user: the identifier is the email, which must not be sent; the id is 42. */
final class User implements UserInterface
{
    public function getId(): int
    {
        return 42;
    }

    public function getUserIdentifier(): string
    {
        return 'ana@example.com';
    }

    public function getRoles(): array
    {
        return ['ROLE_USER'];
    }

    public function eraseCredentials(): void
    {
    }
}
